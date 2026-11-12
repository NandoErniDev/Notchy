import SwiftUI
import Combine
import IOBluetooth
import ApplicationServices

// MARK: - Live-Alert

/// Kurze Meldung, die die Insel für ein paar Sekunden aufspringen lässt:
/// Bluetooth-Gerät verbunden/getrennt, Netzteil, niedriger Akku, Nachricht.
struct LiveAlert: Identifiable, Equatable {
    enum Kind: Equatable { case device, charging, lowBattery, message }

    let id = UUID()
    var kind: Kind
    var symbol: String
    var title: String
    var subtitle: String
    var battery: Int? = nil
    var tint: Color = .white

    static func == (a: LiveAlert, b: LiveAlert) -> Bool {
        a.id == b.id
    }
}

/// Hält genau eine Meldung sichtbar (3,5 s) und arbeitet danach die Warteschlange
/// ab. Meldet über `onChange`, wann die Folge beginnt bzw. vollständig vorbei ist –
/// die Insel klappt darüber auf und danach wieder in den vorherigen Zustand.
final class AlertCenter: ObservableObject {
    @Published private(set) var current: LiveAlert?

    /// So lange steht eine Meldung.
    let hold: TimeInterval = 3.5
    /// Knackiges Aufspringen wie gewünscht.
    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.75)

    var onChange: ((Bool) -> Void)?

    private var queue: [LiveAlert] = []
    private var work: DispatchWorkItem?
    private let limit = 5
    /// Dieselbe Meldung nicht kurz hintereinander wiederholen.
    private var recent: [String: Date] = [:]

    /// Kurzes Protokoll nach /tmp/notchy-alerts.log (Diagnose am Gerät).
    static func log(_ msg: String) {
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n"
        let url = URL(fileURLWithPath: "/tmp/notchy-alerts.log")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    func push(_ alert: LiveAlert) {
        // Gleiche Meldung nicht doppelt in die Schlange legen
        if current == alert || queue.contains(where: { $0.title == alert.title && $0.subtitle == alert.subtitle }) {
            return
        }
        let key = alert.title + "|" + alert.subtitle
        let now = Date()
        if let last = recent[key], now.timeIntervalSince(last) < 10 { return }
        recent[key] = now
        if recent.count > 40 { recent = recent.filter { now.timeIntervalSince($0.value) < 10 } }
        queue.append(alert)
        if queue.count > limit { queue.removeFirst(queue.count - limit) }
        AlertCenter.log("push \(alert.title) · \(alert.subtitle) (Warteschlange \(queue.count))")  
        if current == nil { advance(first: true) }
    }

    func clear() {
        work?.cancel()
        work = nil
        queue.removeAll()
        guard current != nil else { return }
        withAnimation(AlertCenter.spring) { current = nil }
        onChange?(false)
    }

    private func advance(first: Bool = false) {
        work?.cancel()
        guard !queue.isEmpty else {
            withAnimation(AlertCenter.spring) { current = nil }
            onChange?(false)
            return
        }
        let next = queue.removeFirst()
        withAnimation(AlertCenter.spring) { current = next }
        AlertCenter.log("zeige \(next.title)")
        if first || current == nil { onChange?(true) }

        let item = DispatchWorkItem { [weak self] in self?.advance() }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + hold, execute: item)
    }
}

// MARK: - Bluetooth in Echtzeit

/// Verbinden/Trennen sofort mitbekommen: IOBluetooth meldet es direkt, statt auf
/// die gedrosselte `system_profiler`-Abfrage zu warten.
final class BluetoothWatcher: NSObject {
    /// verbunden?, Gerätename, Symbol, Farbe
    var onEvent: ((Bool, String, String, Color) -> Void)?
    /// IOBluetooth liefert nicht immer einen Namen – der lässt sich über die
    /// Adresse in der Geräteliste nachschlagen.
    var nameResolver: ((String?) -> String?)?

    /// Ereignisse pro Gerät entprellen (IOBluetooth meldet Verbindungen mehrfach).
    private var lastEvent: [String: (connected: Bool, at: Date)] = [:]

    private var connectNote: IOBluetoothUserNotification?
    /// Je Gerät eine eigene Abmeldung – `register(forDisconnectNotification:)` gibt es
    /// nur pro Gerät, nicht für alle zusammen.
    private var disconnectNotes: [String: IOBluetoothUserNotification] = [:]

    private var thread: Thread?
    private var started = false

    /// Die Anmeldung bei IOBluetooth kann auf den Bluetooth-Stack warten. Im
    /// Hauptthread bliebe die App dann schon beim Start stehen – deshalb ein
    /// eigener Thread mit eigenem Runloop, der die Ereignisse auch entgegennimmt.
    func start() {
        guard !started else { return }
        started = true
        let t = Thread { [weak self] in
            guard let self else { return }
            self.connectNote = IOBluetoothDevice.register(forConnectNotifications: self,
                                                         selector: #selector(self.didConnect(_:device:)))
            // Bereits verbundene Geräte nachziehen, damit auch deren Trennung ankommt
            for d in (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [] where d.isConnected() {
                self.watchDisconnect(of: d)
            }
            AlertCenter.log("IOBluetooth: connect=\(self.connectNote != nil), Trenner beobachtet=\(self.disconnectNotes.count)")
            RunLoop.current.run()
        }
        t.name = "notchy.bluetooth"
        t.stackSize = 512 * 1024
        thread = t
        t.start()
    }

    deinit {
        connectNote?.unregister()
        disconnectNotes.values.forEach { $0.unregister() }
    }

    @objc private func didConnect(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        watchDisconnect(of: device)
        announce(true, device)
    }

    @objc private func didDisconnect(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        if let addr = device.addressString { disconnectNotes[addr] = nil }
        announce(false, device)
    }

    private func watchDisconnect(of device: IOBluetoothDevice) {
        guard let addr = device.addressString, disconnectNotes[addr] == nil else { return }
        disconnectNotes[addr] = device.register(forDisconnectNotification: self,
                                               selector: #selector(didDisconnect(_:device:)))
    }

    private func announce(_ connected: Bool, _ device: IOBluetoothDevice) {
        let addr = device.addressString
        var name = device.name?.trimmingCharacters(in: .whitespaces) ?? ""
        if name.isEmpty { name = nameResolver?(addr) ?? "" }
        guard !name.isEmpty else {
            AlertCenter.log("Gerät ohne Namen ignoriert (\(addr ?? "?"))")
            return
        }
        // Gleiches Gerät im gleichen Zustand innerhalb von 30 s nicht erneut melden
        if let last = lastEvent[name], last.connected == connected,
           Date().timeIntervalSince(last.at) < 30 {
            return
        }
        lastEvent[name] = (connected, Date())

        let (symbol, tint) = BluetoothWatcher.look(for: name, device: device)
        DispatchQueue.main.async { [weak self] in
            self?.onEvent?(connected, name, symbol, tint)
        }
    }

    /// Passendes SF Symbol nach Gerätetyp – erst der Name (AirPods, Watch), dann
    /// die Bluetooth-Geräteklasse (Maus, Tastatur).
    static func look(for name: String, device: IOBluetoothDevice?) -> (String, Color) {
        let n = name.lowercased()
        if n.contains("airpods") || n.contains("beats") { return ("airpodspro", .white) }
        if n.contains("watch") { return ("applewatch", .white) }
        if n.contains("mouse") || n.contains("maus") || n.contains("mx master") || n.contains("rapoo") {
            return ("computermouse.fill", .white)
        }
        if n.contains("keyboard") || n.contains("tastatur") || n.contains("keys") {
            return ("keyboard.fill", .white)
        }
        // Minor Device Class: 0x40 Tastatur, 0x80 Zeigegerät
        if let d = device {
            let minor = Int(d.classOfDevice & 0x3F)
            if minor == 0x10 || minor == 0x20 || minor == 0x30 { return ("computermouse.fill", .white) }
            if minor == 0x40 || minor == 0x50 { return ("keyboard.fill", .white) }
        }
        return ("dot.radiowaves.left.and.right", .white)
    }
}

// MARK: - Mitteilungen des Systems

/// Liest die sichtbaren Banner der Mitteilungszentrale über die Bedienungshilfen.
/// Das braucht die Freigabe „Bedienungshilfen"; ohne sie passiert schlicht nichts.
final class NotificationWatcher: ObservableObject {
    var onEvent: ((String, String) -> Void)?
    /// Freigabe „Bedienungshilfen" vorhanden?
    @Published private(set) var trusted = AXIsProcessTrusted()

    private var pollTimer: Timer?
    private var trustTimer: Timer?
    /// Zuletzt gemeldete Banner mit Zeitpunkt – verhindert Wiederholungen.
    private var recent: [String: Date] = [:]
    private var lastEmit = Date.distantPast

    /// Ohne Freigabe fragt macOS einmal nach und trägt Notchy in die Liste ein.
    /// Danach wird still nachgesehen: die Beobachtung startet, sobald die
    /// Freigabe erteilt ist – ohne Neustart der App.
    func start() {
        pollTimer?.invalidate(); pollTimer = nil
        trustTimer?.invalidate(); trustTimer = nil
        trusted = AXIsProcessTrusted()
        AlertCenter.log("Mitteilungen: Bedienungshilfen \(trusted ? "freigegeben" : "fehlen")")

        guard trusted else {
            // Der Hinweis von macOS wird im Hintergrund angefordert: wartet das
            // System auf eine Antwort, soll die Insel trotzdem erscheinen.
            DispatchQueue.global(qos: .userInitiated).async {
                _ = AXIsProcessTrustedWithOptions(
                    [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
            let t = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                self?.checkTrust()
            }
            RunLoop.main.add(t, forMode: .common)
            trustTimer = t
            return
        }
        beginPolling()
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func checkTrust() {
        let ok = AXIsProcessTrusted()
        guard ok != trusted else { return }
        trusted = ok
        AlertCenter.log("Mitteilungen: Bedienungshilfen \(ok ? "freigegeben" : "entzogen")")
        guard ok else { stop(); return }
        trustTimer?.invalidate()
        trustTimer = nil
        beginPolling()
    }

    private func beginPolling() {
        guard pollTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.poll()
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
        poll()
    }

    /// Alle laufenden Prozesse, die Banner zeigen können. Je nach macOS-Version
    /// heißt der Prozess anders – deshalb über die Kennung suchen.
    private func bannerApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { app in
            guard let id = app.bundleIdentifier?.lowercased() else { return false }
            return id.contains("notificationcenter") || id.contains("usernotificationsui")
        }
    }

    private func poll() {
        guard AXIsProcessTrusted() else { checkTrust(); return }

        var found: [(String, String)] = []
        for app in bannerApps() {
            collectBanners(of: app, into: &found)
        }
        guard !found.isEmpty else { return }

        // Dieselbe Meldung wird 60 s lang nicht erneut gezeigt, und höchstens
        // eine alle 4 s – sonst flutet die Mitteilungszentrale die Insel.
        let now = Date()
        for (title, body) in found {
            let key = title + "|" + body
            if let last = recent[key], now.timeIntervalSince(last) < 60 { continue }
            guard now.timeIntervalSince(lastEmit) > 4 else { return }
            recent[key] = now
            lastEmit = now
            if recent.count > 40 { recent = recent.filter { now.timeIntervalSince($0.value) < 60 } }
            AlertCenter.log("Mitteilung: \(title)")
            onEvent?(title, body)
            return
        }
    }

    private func attr(_ e: AXUIElement, _ name: String) -> String {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return "" }
        return (v as? String) ?? ""
    }

    private func size(of e: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &v) == .success,
              let raw = v, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var cg = CGSize.zero
        guard AXValueGetValue(raw as! AXValue, .cgSize, &cg) else { return nil }
        return cg
    }

    private func collectBanners(of app: NSRunningApplication, into found: inout [(String, String)]) {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
              let list = windows as? [AXUIElement] else { return }

        for w in list {
            // Echte Mitteilungen sind kleine Dialog-Fenster (subrole
            // AXSystemDialog). Desktop-Widgets heißen zwar im Fenstertitel
            // „Featured" oder „Date" und enthalten auch Text, sind aber
            // AXUnknown – die dürfen nicht als Meldung durchgehen.
            guard attr(w, kAXSubroleAttribute) == "AXSystemDialog",
                  let box = size(of: w),
                  box.width >= 300, box.width <= 620,
                  box.height >= 50, box.height <= 220 else { continue }
            var texts: [String] = []
            collect(w, into: &texts, depth: 0)
            guard texts.count >= 2 else { continue }
            let title = texts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty,
                  title != "Mitteilungszentrale", title != "Notification Center" else { continue }
            // Zustimmungsdialoge von macOS sind keine Mitteilungen.
            if texts.contains(where: { $0.contains("wants access to control") || $0 == "Don’t Allow" }) {
                continue
            }
            found.append((title, texts[1]))
        }
    }

    /// Diagnose (nur mit --dump-ax): zeigt, welche Fenster die Mitteilungs-
    /// Prozesse anbieten – Banner und Widgets sehen sich sonst zum Verwechseln ähnlich.
    static func dumpAX() {
        print("Bedienungshilfen:", AXIsProcessTrusted())
        func text(_ e: AXUIElement, _ a: String) -> String {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return "-" }
            return (v as? String) ?? "-"
        }
        func size(_ e: AXUIElement) -> String {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &v) == .success,
                  let raw = v, CFGetTypeID(raw) == AXValueGetTypeID() else { return "-" }
            var cg = CGSize.zero
            guard AXValueGetValue(raw as! AXValue, .cgSize, &cg) else { return "-" }
            return "\(Int(cg.width))x\(Int(cg.height))"
        }
        func tree(_ e: AXUIElement, _ depth: Int) {
            guard depth < 4 else { return }
            let pad = String(repeating: "  ", count: depth + 2)
            var v: CFTypeRef?
            var val = ""
            if AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success,
               let s = v as? String { val = " value=\(s.prefix(40))" }
            print("\(pad)\(text(e, kAXRoleAttribute)) sub=\(text(e, kAXSubroleAttribute)) title=\(text(e, kAXTitleAttribute))\(val)")
            var kids: CFTypeRef?
            guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
                  let list = kids as? [AXUIElement] else { return }
            for k in list.prefix(12) { tree(k, depth + 1) }
        }
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier?.lowercased(),
                  id.contains("notificationcenter") || id.contains("usernotificationsui") else { continue }
            print("\n### \(id)")
            let root = AXUIElementCreateApplication(app.processIdentifier)
            var windows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
                  let list = windows as? [AXUIElement] else { print("  (keine Fenster)"); continue }
            for w in list {
                print("  Fenster \(size(w)) role=\(text(w, kAXRoleAttribute)) sub=\(text(w, kAXSubroleAttribute)) title=\(text(w, kAXTitleAttribute))")
                tree(w, 0)
            }
        }
    }

    /// Sammelt die sichtbaren Texte eines Fensters (begrenzte Tiefe, damit die
    /// Abfrage leicht bleibt).
    private func collect(_ element: AXUIElement, into out: inout [String], depth: Int) {
        guard depth < 6, out.count < 6 else { return }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        let r = role as? String ?? ""

        if r == kAXStaticTextRole as String || r == kAXTextFieldRole as String {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
               let s = value as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(s)
            }
        }

        var children: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let kids = children as? [AXUIElement] else { return }
        for k in kids { collect(k, into: &out, depth: depth + 1) }
    }
}

// MARK: - Darstellung des Akkustands

/// Kleiner Ring rechts in der Meldung: Füllstand plus Zahl.
struct BatteryRing: View {
    var level: Int

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.15), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: max(0.03, min(1, Double(level) / 100)))
                .stroke(level <= 20 ? Color.orange : Color.green,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(level)")
                .font(.system(size: 8, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: 22, height: 22)
    }
}
