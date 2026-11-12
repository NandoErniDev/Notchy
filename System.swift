import Foundation
import Combine
import IOKit
import IOKit.ps
import CoreWLAN
import CoreLocation

// MARK: - Akku

/// Akkustand über IOKit (IOPS). Aktualisiert sich ereignisgesteuert über den
/// Run-Loop-Source der Power-Sources – kein Polling im Hintergrund.
final class BatteryManager: ObservableObject {
    @Published var level: Int = 0
    @Published var charging = false
    @Published var charged = false
    @Published var onPower = false
    @Published var minutesLeft: Int? = nil
    @Published var available = false

    weak var notify: NotificationManager?
    private var source: CFRunLoopSource?
    private var warned = false

    private static let callback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in
        guard let ctx else { return }
        Unmanaged<BatteryManager>.fromOpaque(ctx).takeUnretainedValue().refresh()
    }

    init() {
        if let s = IOPSNotificationCreateRunLoopSource(BatteryManager.callback,
                                                       Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() {
            source = s
            CFRunLoopAddSource(CFRunLoopGetMain(), s, .defaultMode)
        }
        refresh()
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode) }
    }

    func refresh() {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else { return }
        var found = false
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            guard (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            found = true
            let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 0
            let maxCap = d[kIOPSMaxCapacityKey] as? Int ?? 100
            let pct = maxCap > 0 ? Int((Double(cur) / Double(maxCap) * 100).rounded()) : cur
            let nowCharging = d[kIOPSIsChargingKey] as? Bool ?? false
            let nowOnPower = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            let timeToEmpty = d[kIOPSTimeToEmptyKey] as? Int ?? -1

            if pct != level { level = pct }
            if nowCharging != charging { charging = nowCharging }
            let nowCharged = d[kIOPSIsChargedKey] as? Bool ?? false
            if nowCharged != charged { charged = nowCharged }
            if nowOnPower != onPower {
                onPower = nowOnPower
                if nowOnPower { notify?.show(.info, "Netzteil angeschlossen", "Akku \(pct) %") }
            }
            let left: Int? = (nowCharging || timeToEmpty <= 0) ? nil : timeToEmpty
            if left != minutesLeft { minutesLeft = left }

            // Einmalige Warnung pro Entladevorgang unter 20 %
            if pct <= 20, !nowCharging, !warned {
                warned = true
                notify?.show(.warning, "Akku fast leer", "Noch \(pct) %")
            } else if nowCharging || pct > 25 {
                warned = false
            }
        }
        if available != found { available = found }
    }
}

// MARK: - Bluetooth (inkl. AirPods und Apple Watch)

struct BluetoothDevice: Identifiable, Equatable {
    var id: String
    var name: String
    var connected: Bool
    var address: String = ""
    var left: Int? = nil
    var right: Int? = nil
    var caseLevel: Int? = nil
    var mainLevel: Int? = nil
    var minorType: String = ""
    var kind: Kind = .other

    enum Kind { case airpods, watch, other }

    var symbol: String {
        switch kind {
        case .airpods: return "airpodspro"
        case .watch: return "applewatch"
        case .other: return minorType.lowercased().contains("keyboard") ? "keyboard" : "dot.radiowaves.left.and.right"
        }
    }
}

/// Bluetooth-Geräte über `system_profiler SPBluetoothDataType`. Das ist der einzige
/// von macOS bereitgestellte Weg, der auch die Akkustände von AirPods nennt;
/// CoreBluetooth liefert nur BLE-Geräte ohne Namen. Abfrage läuft gedrosselt im
/// Hintergrund, nie im Leerlauf.
final class BluetoothManager: ObservableObject {
    @Published var devices: [BluetoothDevice] = []
    @Published var available = false

    private let q = DispatchQueue(label: "notchy.bluetooth")
    private var busy = false
    private var last = Date.distantPast

    var airpods: BluetoothDevice? { devices.first { $0.kind == .airpods && $0.connected } }
    var watch: BluetoothDevice? { devices.first { $0.kind == .watch } }
    var connected: [BluetoothDevice] { devices.filter(\.connected) }

    /// `force` überspringt die Drosselung (z. B. wenn die Seite geöffnet wird).
    func refresh(force: Bool = false) {
        guard !busy else { return }
        guard force || Date().timeIntervalSince(last) > 15 else { return }
        last = Date()
        busy = true
        q.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPBluetoothDataType"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var text = ""
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                text = String(data: data, encoding: .utf8) ?? ""
            } catch {
                text = ""
            }
            let parsed = BluetoothManager.parse(text)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if parsed != self.devices { self.devices = parsed }
                let ok = !parsed.isEmpty || text.contains("Bluetooth Controller")
                if ok != self.available { self.available = ok }
            }
        }
    }

    /// Toleranter Parser für die Textausgabe: Abschnitte (Connected/Not Connected),
    /// Geräte mit 10 Leerzeichen Einrückung, Felder darunter.
    static func parse(_ text: String) -> [BluetoothDevice] {
        var out: [BluetoothDevice] = []
        var section = ""
        var cur: BluetoothDevice?

        func flush() {
            guard var c = cur else { return }
            c.id = c.address.isEmpty ? c.name : c.address
            if !c.name.isEmpty { out.append(c) }
            cur = nil
        }

        for raw in text.components(separatedBy: "\n") {
            let indent = raw.prefix(while: { $0 == " " }).count
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasSuffix(":") && !line.contains(": ") {
                let head = String(line.dropLast())
                if indent <= 6 {
                    if head == "Connected" || head == "Not Connected" {
                        flush()
                        section = head
                    } else {
                        flush()
                        section = ""
                    }
                    continue
                }
                // Gerät (Einrückung 10) – der Controller steht auf Ebene 6
                if !section.isEmpty {
                    flush()
                    let name = head.replacingOccurrences(of: "\u{FFFC}", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    cur = BluetoothDevice(id: name, name: name, connected: section == "Connected")
                }
                continue
            }

            guard var c = cur, let i = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<i]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "Address": c.address = val
            case "Minor Type": c.minorType = val
            case "Left Battery Level": c.left = pct(val)
            case "Right Battery Level": c.right = pct(val)
            case "Case Battery Level": c.caseLevel = pct(val)
            case "Battery Level": c.mainLevel = pct(val)
            default: break
            }
            cur = c
        }
        flush()

        for i in out.indices {
            let n = out[i].name.lowercased()
            if n.contains("airpods") || n.contains("beats") { out[i].kind = .airpods }
            else if n.contains("watch") { out[i].kind = .watch }
            else { out[i].kind = .other }
        }
        return out
    }

    private static func pct(_ s: String) -> Int? {
        let digits = s.prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : Int(digits)
    }
}

// MARK: - WLAN

/// Netzwerkname und Signal über CoreWLAN. Die SSID gibt macOS nur mit erteilter
/// Ortungsfreigabe heraus – ohne Freigabe zeigt Notchy bewusst nur den Zustand.
final class WiFiManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var ssid = ""
    @Published var connected = false
    @Published var rssi = 0
    @Published var powered = false
    @Published var locationAllowed = false

    private let iface = CWWiFiClient.shared().interface()
    private let loc = CLLocationManager()
    private var timer: Timer?

    override init() {
        super.init()
        loc.delegate = self
        // Ortungsfreigabe erst beim Öffnen der Systemseite anfragen, nicht beim Start
        locationAllowed = loc.authorizationStatus == .authorized
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in self?.refresh() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    deinit { timer?.invalidate() }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        locationAllowed = manager.authorizationStatus == .authorized
        refresh()
    }

    /// Fragt die Freigabe an, die macOS für den Netzwerknamen verlangt.
    func requestAccess() {
        if loc.authorizationStatus == .notDetermined {
            loc.requestWhenInUseAuthorization()
        }
        locationAllowed = loc.authorizationStatus == .authorized
    }

    func refresh() {
        guard let iface else { return }
        let p = iface.powerOn()
        if p != powered { powered = p }
        let name = iface.ssid() ?? ""
        if name != ssid { ssid = name }
        let c = name.isEmpty ? false : true
        if c != connected { connected = c }
        let r = iface.rssiValue()
        if r != rssi { rssi = r }
    }

    /// 0…1 für Balken
    var strength: Double {
        guard connected else { return 0 }
        return min(1, max(0, Double(rssi + 90) / 60))
    }

    var title: String {
        if !powered { return "WLAN aus" }
        if connected { return ssid.isEmpty ? "Verbunden" : ssid }
        return "Kein Netzwerk"
    }
}

// MARK: - Sammelstelle

/// Hält die Systemquellen an einer Stelle und reicht deren Änderungen gesammelt
/// an die Oberfläche weiter (eine Aktualisierung statt vieler).
final class SystemMonitor: ObservableObject {
    let battery = BatteryManager()
    let bluetooth = BluetoothManager()
    let wifi = WiFiManager()
    private var bag = Set<AnyCancellable>()

    init() {
        for obj in [battery.objectWillChange, bluetooth.objectWillChange, wifi.objectWillChange] {
            obj.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
        bluetooth.refresh(force: true)
    }

    func refreshAll() {
        battery.refresh()
        bluetooth.refresh(force: true)
        wifi.refresh()
    }
}
