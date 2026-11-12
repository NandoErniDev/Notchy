import Foundation
import Combine
import AppKit

/// Abgeschlossene Sitzung. Gespeichert werden nur Start und Ende – keine Inhalte,
/// keine Tastendrücke, keine App-Namen pro Sekunde.
struct CodingRecord: Codable, Identifiable {
    var id = UUID()
    var start: Date
    var end: Date
}

struct CodingDay: Identifiable {
    var day: Date
    var label: String
    var seconds: Double
    var id: Date { day }
}

func fmtDur(_ s: Double) -> String {
    guard s.isFinite, s > 0 else { return "0 min" }
    let mins = Int(s / 60)
    if mins < 1 { return "< 1 min" }
    if mins < 60 { return "\(mins) min" }
    let h = mins / 60, m = mins % 60
    return m == 0 ? "\(h) h" : "\(h) h \(m) min"
}

func fmtClock(_ s: Double) -> String {
    let t = max(0, Int(s))
    let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

/// Coding-Sitzungen: Start, Pause, Fortsetzen, Ende, Tages- und Wochensumme.
/// Alles lokal in den UserDefaults. Automatische Erkennung ist optional und
/// schaut nur auf die aktive App – nie auf Inhalte.
final class CodingSessionManager: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var paused = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var today: Double = 0
    @Published private(set) var days: [CodingDay] = []
    @Published private(set) var autoDetect: Bool

    weak var notify: NotificationManager?

    private(set) var records: [CodingRecord] = []
    private var startedAt: Date?
    private var segmentStart: Date?
    private var tick: Timer?
    private var activation: NSObjectProtocol?

    private let key = "notchy.coding.records"
    private let autoKey = "notchy.coding.auto"

    /// Apps, die als Coding-Umgebung gelten (nur Bundle-IDs, keine Fensterinhalte).
    static let codeApps: [(String, String)] = [
        ("com.apple.dt.Xcode", "Xcode"),
        ("com.microsoft.VSCode", "VS Code"),
        ("com.todesktop.230313mzl4w4u92", "Cursor"),
        ("com.apple.Terminal", "Terminal"),
        ("com.googlecode.iterm2", "iTerm"),
        ("dev.warp.Warp-Stable", "Warp"),
    ]

    init() {
        autoDetect = UserDefaults.standard.bool(forKey: autoKey)
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([CodingRecord].self, from: data) {
            records = list
        }
        refreshStats()
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, self.autoDetect else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self.autoReact(to: app?.bundleIdentifier)
        }
    }

    deinit {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        tick?.invalidate()
    }

    // MARK: Steuerung

    func start() {
        guard !running else { return }
        running = true
        paused = false
        elapsed = 0
        startedAt = Date()
        segmentStart = Date()
        beginTick()
        refreshStats()
        notify?.show(.success, "Coding-Sitzung gestartet")
    }

    func pause() {
        guard running, !paused else { return }
        accumulate()
        paused = true
        notify?.show(.info, "Sitzung pausiert")
    }

    func resume() {
        guard running, paused else { return }
        segmentStart = Date()
        paused = false
        notify?.show(.info, "Sitzung läuft weiter")
    }

    func togglePause() { paused ? resume() : pause() }

    func end() {
        guard running else { return }
        accumulate()
        if let s = startedAt {
            let rec = CodingRecord(start: s, end: Date())
            if rec.end.timeIntervalSince(rec.start) >= 5 {
                records.append(rec)
                save()
                notify?.show(.success, "Sitzung beendet", fmtDur(rec.end.timeIntervalSince(rec.start)))
            }
        }
        running = false
        paused = false
        elapsed = 0
        startedAt = nil
        segmentStart = nil
        tick?.invalidate()
        tick = nil
        refreshStats()
    }

    func setAutoDetect(_ on: Bool) {
        autoDetect = on
        UserDefaults.standard.set(on, forKey: autoKey)
        if on {
            autoReact(to: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        } else if running, paused {
            resume()
        }
    }

    // MARK: Innerei

    private func accumulate() {
        guard let s = segmentStart else { return }
        elapsed += max(0, Date().timeIntervalSince(s))
        segmentStart = nil
    }

    private func beginTick() {
        tick?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tickFired() }
        RunLoop.main.add(t, forMode: .common)
        tick = t
    }

    private func tickFired() {
        guard running else { return }
        if !paused {
            accumulate()
            segmentStart = Date()
        }
        if autoDetect {
            autoReact(to: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        }
        refreshStats()
    }

    /// Automatik: Sitzung starten, wenn eine Coding-App nach vorn kommt; pausieren,
    /// wenn eine andere App länger als einen Takt vorn ist.
    private func autoReact(to bundleID: String?) {
        guard autoDetect, let bundleID else { return }
        let isCode = CodingSessionManager.codeApps.contains { $0.0 == bundleID }
        if isCode {
            if !running { start() } else if paused { resume() }
        } else if running, !paused {
            pause()
        }
    }

    // MARK: Zahlen

    private func refreshStats() {
        let cal = Calendar.current
        let now = Date()

        let liveToday = records.reduce(0.0) { sum, r in
            sum + CodingSessionManager.overlap(r, day: now, calendar: cal)
        }
        let live = running ? elapsed : 0
        let total = liveToday + live
        if abs(total - today) > 0.5 { today = total }
        if abs(live - elapsed) > 0.5 && !running { elapsed = 0 }

        let f = DateFormatter()
        f.locale = Locale(identifier: "de_DE")
        f.dateFormat = "EE"
        var list: [CodingDay] = []
        for offset in stride(from: 6, through: 0, by: -1) {
            guard let day = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            var secs = records.reduce(0.0) { $0 + CodingSessionManager.overlap($1, day: day, calendar: cal) }
            if offset == 0 { secs += live }
            list.append(CodingDay(day: cal.startOfDay(for: day), label: f.string(from: day), seconds: secs))
        }
        days = list
    }

    private static func overlap(_ r: CodingRecord, day: Date, calendar cal: Calendar) -> Double {
        let start = cal.startOfDay(for: day)
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return 0 }
        let from = max(r.start, start), to = min(r.end, end)
        return max(0, to.timeIntervalSince(from))
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func clearHistory() {
        records.removeAll()
        save()
        refreshStats()
    }
}
