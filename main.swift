import SwiftUI
import AppKit
import Combine
import CoreImage
import UniformTypeIdentifiers
import IOKit.pwr_mgt

enum Page { case music, shelf }
enum Zone { case airdrop, files }

// MARK: - Helpers

extension NSImage {
    /// Durchschnittsfarbe des Covers (für die Wellenform, wie bei Apple)
    var accent: Color? {
        guard let tiff = tiffRepresentation, let ci = CIImage(data: tiff) else { return nil }
        let f = CIFilter(name: "CIAreaAverage",
                         parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)])
        guard let out = f?.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        CIContext().render(out, toBitmap: &px, rowBytes: 4,
                           bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let c = NSColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.usingColorSpace(.deviceRGB)?.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: Double(h), saturation: Double(min(1, max(0.35, s))), brightness: Double(max(0.85, b)))
    }
}

func fmt(_ t: Double) -> String {
    guard t.isFinite else { return "0:00" }
    let s = max(0, Int(t.rounded()))
    return String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - Now Playing (System-Info, dieselbe Quelle wie die Statusleiste)

final class NowPlaying {
    private typealias InfoCallback = @convention(block) (CFDictionary?) -> Void
    private typealias GetInfo = @convention(c) (DispatchQueue, InfoCallback) -> Void
    private let fn: GetInfo?
    let available: Bool

    struct Info {
        var title = ""
        var artist = ""
        var live = false
        var duration: Double = 0
        var elapsed: Double = 0
        var rate: Double = 0
        var artURL = ""
        var art: NSImage? = nil
    }

    init() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let h = dlopen(path, RTLD_NOW),
              let s = dlsym(h, "MRMediaRemoteGetNowPlayingInfo") else {
            fn = nil
            available = false
            return
        }
        fn = unsafeBitCast(s, to: GetInfo.self)
        available = true
    }

    /// Liefert die System-Now-Playing-Info (Titel, Live-Status, Dauer, Cover) auf dem Main-Thread.
    func fetch(_ done: @escaping (Info) -> Void) {
        guard let fn else { done(Info()); return }
        let cb: InfoCallback = { dict in
            var info = Info()
            if let d = dict as? [String: Any] {
                info.title = d["kMRMediaRemoteNowPlayingInfoTitle"] as? String ?? ""
                info.artist = d["kMRMediaRemoteNowPlayingInfoArtist"] as? String ?? ""
                info.duration = (d["kMRMediaRemoteNowPlayingInfoDuration"] as? Double) ?? 0
                info.elapsed = (d["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? Double) ?? 0
                info.rate = (d["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? Double) ?? 0
                if let b = d["kMRMediaRemoteNowPlayingInfoIsAlwaysLive"] as? Bool { info.live = b }
                else if let n = d["kMRMediaRemoteNowPlayingInfoIsAlwaysLive"] as? Int { info.live = n != 0 }
                if let data = d["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data {
                    info.art = NSImage(data: data)
                }
                // Meist liefert das System nur eine URL zum Cover (z. B. mzstatic für Apple Music);
                // die zeigt immer den laufenden Titel – anders als das Artwork aus Music.app.
                if let s = d["kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] as? String, s.hasPrefix("http") {
                    info.artURL = s
                }
            }
            done(info)
        }
        fn(DispatchQueue.main, cb)
    }
}

// MARK: - Media (Spotify / Apple Music via AppleScript)

final class MediaController: ObservableObject {
    @Published var app: String? = nil
    @Published var title = ""
    @Published var artist = ""
    @Published var playing = false
    @Published var art: NSImage? = nil
    @Published var tint: Color = .green
    @Published var position: Double = 0
    @Published var duration: Double = 1
    /// Takt für Fortschrittsbalken und Wellenform (wird 20x/s weitergeschoben)
    @Published var clock = Date()
    var stamp = Date()
    /// Nach einem Sprung kurz keine Poll-Position übernehmen (Spotify meldet die alte nach)
    private var seekUntil = Date.distantPast
    /// Live-Radio/Stream: keine Dauer, kein Springen, Stopp-Knopf wie in Music
    @Published var isLive = false
    /// Favorit (Apple Music) – nur dort verfügbar
    @Published var liked = false
    private let np = NowPlaying()
    private var remoteArtTitle = "" // Titel, für den das Cover aus der System-Info kam
    private var lastArtURL = ""
    private let q = DispatchQueue(label: "notchy.media")
    private var timer: Timer?
    private var clockTimer: Timer?
    private var lastArt = ""
    private var lastDur: Double = 1        // nur auf Queue q benutzt
    private var lastDurKey = ""            // Titel/Artist zur zuletzt bekannten Dauer
    private var lastMusicKey = ""   // nur auf Queue q benutzt
    private var musicImg: NSImage? // nur auf Queue q benutzt
    private var npHasArtURL = false // System liefert Cover-URLs -> AppleScript-Artwork nicht mehr nutzen
    private var npTimer: Timer?

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.poll() }
        // Eigener Takt: SwiftUI drosselt Animation-Timelines in einem Panel ohne Fokus,
        // deshalb wird die Zeit hier selbst vorgegeben (20 Hz) und der Balken läuft flüssig.
        clockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            guard let self, self.playing else { return }
            self.clock = Date()
        }
        // System-Now-Playing öfter abfragen als die AppleScript-Steuerung: Cover und
        // Live-Status hängen so nicht mehr am 1,5-s-Takt.
        npTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshNowPlaying()
        }
        // auch während Scrollen/Drag weiterlaufen (Event-Tracking-Modus)
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        if let clockTimer { RunLoop.main.add(clockTimer, forMode: .common) }
        if let npTimer { RunLoop.main.add(npTimer, forMode: .common) }
        poll()
        refreshNowPlaying()
    }

    private func running(_ id: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
    }

    private func run(_ src: String) -> String? {
        var err: NSDictionary?
        let r = NSAppleScript(source: src)?.executeAndReturnError(&err)
        return err == nil ? r?.stringValue : nil
    }

    private func runData(_ src: String) -> Data? {
        var err: NSDictionary?
        let r = NSAppleScript(source: src)?.executeAndReturnError(&err)
        return err == nil ? r?.data : nil
    }

    /// AppleScript liefert Zahlen lokalisiert formatiert (deutsch: "240.000" für 240000,
    /// "42,3" als Dezimalzahl). Deshalb Tausendertrenner entfernen und den Dezimaltrenner
    /// auf "." bringen – sonst wird aus 240000 ms eine Dauer von 0,24 s.
    private func num(_ s: String) -> Double {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let g = Locale.current.groupingSeparator, !g.isEmpty {
            t = t.replacingOccurrences(of: g, with: "")
        }
        t = t.replacingOccurrences(of: "\u{00a0}", with: "")
            .replacingOccurrences(of: "\u{202f}", with: "")
            .replacingOccurrences(of: "'", with: "")
        if let dec = Locale.current.decimalSeparator, dec != "." {
            t = t.replacingOccurrences(of: dec, with: ".")
        }
        t = t.replacingOccurrences(of: ",", with: ".")
        return Double(t) ?? 0
    }

    func poll() {
        q.async { [weak self] in
            guard let self else { return }
            var best: (app: String, title: String, artist: String, playing: Bool, art: String, pos: Double, dur: Double, liked: Bool)?
            for (name, id) in [("Spotify", "com.spotify.client"), ("Music", "com.apple.Music")] where self.running(id) {
                // Apple Music liefert zusätzlich den Favoriten-Status (Stern in der Steuerung)
                let tail = name == "Spotify"
                    ? " & \"§\" & (artwork url of current track)"
                    : " & \"§\" & (favorited of current track as string)"
                let src = "tell application \"\(name)\" to return (name of current track) & \"§\" & (artist of current track) & \"§\" & (player state as string) & \"§\" & (player position as string) & \"§\" & (duration of current track as string)\(tail)"
                guard let out = self.run(src) else { continue }
                let p = out.components(separatedBy: "§")
                guard p.count >= 5 else { continue }
                let raw = self.num(p[4]) / (name == "Spotify" ? 1000 : 1)   // Spotify: Millisekunden
                // Apple Music liefert für nicht geladene Titel "missing value" -> Dauer unbekannt (0).
                // Nur für denselben Titel die zuletzt bekannte Dauer weiterverwenden, sonst wäre
                // der Balken künstlich nach einer Sekunde voll.
                let key = p[0] + "§" + p[1]
                var dur = raw
                if dur > 1 {
                    self.lastDur = dur
                    self.lastDurKey = key
                } else {
                    dur = (key == self.lastDurKey) ? self.lastDur : 0
                }
                let fav = name == "Music" && p.count > 5 && p[5].trimmingCharacters(in: .whitespaces).lowercased() == "true"
                let item = (app: name, title: p[0], artist: p[1], playing: p[2] == "playing",
                            art: name == "Spotify" && p.count > 5 ? p[5] : "",
                            pos: self.num(p[3]), dur: max(dur, 1), liked: fav)
                if best == nil || (item.playing && !best!.playing) { best = item }
            }
            let isMusic = best?.app == "Music"
            if isMusic {
                let key = (best?.title ?? "") + "§" + (best?.artist ?? "")
                if key != self.lastMusicKey {
                    self.lastMusicKey = key
                    self.musicImg = self.runData("tell application \"Music\" to get raw data of artwork 1 of current track")
                        .flatMap { NSImage(data: $0) }
                }
            } else {
                self.lastMusicKey = ""
                self.musicImg = nil
            }
            let mImg = self.musicImg
            DispatchQueue.main.async {
                self.app = best?.app
                self.title = best?.title ?? ""
                self.artist = best?.artist ?? ""
                self.playing = best?.playing ?? false
                self.liked = best?.liked ?? false
                if Date() >= self.seekUntil {
                    self.position = best?.pos ?? 0
                }
                self.duration = best?.dur ?? 0        // 0 = Dauer unbekannt
                self.stamp = Date()
                self.clock = Date()
                if best == nil { self.isLive = false }
                if isMusic {
                    self.lastArt = "music"
                    // AppleScript hängt bei Radio einen Titel nach: sobald die System-Info
                    // Cover-URLs liefert, wird nur noch die benutzt.
                    if !self.npHasArtURL { self.setArt(mImg) }
                } else {
                    let a = best?.art ?? ""
                    if a != self.lastArt { self.lastArt = a; self.loadArt(a) }
                }
            }
        }
    }

    private func setArt(_ img: NSImage?) {
        art = img
        tint = img?.accent ?? .green
    }

    private func loadArt(_ s: String) {
        guard let url = URL(string: s), !s.isEmpty else { setArt(nil); return }
        URLSession.shared.dataTask(with: url) { d, _, _ in
            let img = d.flatMap { NSImage(data: $0) }
            DispatchQueue.main.async { self.setArt(img) }
        }.resume()
    }

    /// Live-Status, Cover und – falls AppleScript nichts liefert – Dauer/Position
    /// aus der System-Now-Playing-Info holen.
    private func refreshNowPlaying() {
        guard np.available else { return }
        np.fetch { info in
            guard !info.title.isEmpty else { return }
            self.isLive = info.live
            if self.duration <= 1, info.duration > 1, Date() >= self.seekUntil {
                self.duration = info.duration
                self.position = info.elapsed
                self.stamp = Date()
                self.clock = Date()
            }
            let key = info.title + "§" + info.artist
            if let art = info.art, key != self.remoteArtTitle {
                self.remoteArtTitle = key
                self.setArt(art)
            } else if !info.artURL.isEmpty {
                self.npHasArtURL = true
                if info.artURL != self.lastArtURL {
                    self.lastArtURL = info.artURL
                    self.remoteArtTitle = key
                    self.loadRemoteArt(info.artURL)
                }
            }
        }
    }

    /// Cover über die System-URL laden; eine verspätete Antwort darf ein neueres Cover
    /// nicht überschreiben.
    private func loadRemoteArt(_ s: String) {
        guard let url = URL(string: s) else { return }
        URLSession.shared.dataTask(with: url) { d, _, _ in
            let img = d.flatMap { NSImage(data: $0) }
            DispatchQueue.main.async {
                guard s == self.lastArtURL, let img else { return }
                self.setArt(img)
            }
        }.resume()
    }

    /// Live-Streams lassen sich nicht springen – Apple zeigt dafür einen Stopp-Knopf.
    func stopPlayback() {
        guard let app else { return }
        send(app == "Music" ? "stop" : "pause")
    }

    /// Favorit umschalten (Apple Music); Spotify bietet dafür kein AppleScript.
    func toggleLike() {
        guard app == "Music" else { return }
        q.async { [weak self] in
            _ = self?.run("tell application \"Music\" to set favorited of current track to not (favorited of current track)")
            self?.poll()
        }
    }

    func send(_ cmd: String) {
        guard let app else { return }
        q.async { [weak self] in
            _ = self?.run("tell application \"\(app)\" to \(cmd)")
            self?.poll()
        }
    }

    /// Vorschau beim Ziehen am Balken: folgt dem Finger, gesprungen wird erst am Ende
    func scrub(to fraction: Double) {
        guard fraction.isFinite, duration > 1 else { return }
        let f = min(1, max(0, fraction))
        position = f * duration
        stamp = Date()
        clock = Date()
        seekUntil = Date().addingTimeInterval(2)
    }

    func seek(_ seconds: Double) {
        guard let app, duration > 1 else { return }
        let s = min(max(0, seconds), duration)
        position = s
        stamp = Date()
        clock = Date()
        seekUntil = Date().addingTimeInterval(1.5)
        q.async { [weak self] in
            _ = self?.run("tell application \"\(app)\" to set player position to \(s)")
            self?.poll()
        }
    }
}

// MARK: - Federn (Dynamic Island)

/// Auf-/Zuklappen: ein einziger Spring für Breite und Höhe, damit die Form gleichmäßig
/// wächst statt sich in einem Zwischenstadium zu verziehen (wie die Insel auf dem iPhone).
/// Apple rechnet Federn über Dauer und Bounce (Spring(duration:bounce:));
/// bounce > 0 lässt die Insel kurz überschwingen, statt hart zu stoppen.
let islandOpenSpring   = Animation.spring(duration: 0.45, bounce: 0.18)
/// Zuklappen ist knapper, federt dafür sichtbar nach
let islandCloseSpring  = Animation.spring(duration: 0.34, bounce: 0.30)
/// Aufklappen wie auf dem iPhone: die Breite zieht zuerst an, die Höhe folgt
/// leicht versetzt. Dadurch entsteht der Blob-Verlauf statt eines Rechtecks, das
/// in beiden Achsen gleichzeitig wächst.
let islandOpenWidth    = Animation.spring(duration: 0.30, bounce: 0.10)
let islandOpenHeight   = Animation.spring(duration: 0.40, bounce: 0.22)
/// Wobble: das Nachfedern der Insel (leichtes Überschwingen, dann ausklingen)
let islandWobbleSpring = Animation.spring(duration: 0.42, bounce: 0.55)
/// Seitenwechsel (Musik <-> Dateien)
let islandPageSpring   = Animation.spring(duration: 0.36, bounce: 0.10)

// MARK: - Model

final class Model: ObservableObject {
    @Published var expanded = false
    @Published var page: Page = .shelf
    /// Läuft gerade ein Seitenwechsel? Nur dann schieben die Seiten seitlich ein.
    /// Beim Öffnen wachsen sie stattdessen aus der Kapsel heraus.
    @Published var pageSwitching = false
    /// Wie stark die Insel beim Öffnen und Schließen nachfedert (am Gerät abgestimmt).
    static let openBounce = 0.32
    static let closeBounce = 0.38

    // MARK: Live-Alerts

    let alerts = AlertCenter()
    let bluetoothWatcher = BluetoothWatcher()
    let notificationWatcher = NotificationWatcher()
    /// Größe der Insel, solange eine kurze Meldung angezeigt wird.
    let alertSize = CGSize(width: 322, height: 62)
    private var alertWasExpanded = false
    private var lastConnected: Set<String> = []
    private var lowWarned = false
    /// Bei bereits verbundenen Geräten meldet IOBluetooth beim Start ein „Verbinden".
    /// Die ersten Sekunden bleiben deshalb still.
    private let startedAt = Date()
    private var sawInitialDevices = false
    /// Musik-Anzeige (Cover + Wellenform) per Klick auf die Wellenform ausgeblendet
    @Published var mediaHidden = false
    @Published var files: [URL] = []
    @Published var zone: Zone? = nil
    @Published var dir = 1

    // Statusleisten-Geometrie – die Insel schwebt als Pille unter der Statusleiste
    @Published var notch = false            // echter Notch (Kamera-Aussparung) vorhanden?
    @Published var topInset: CGFloat = 3    // Abstand zur Oberkante (unter Menüleiste bzw. Notch)
    // Proportionen wie auf dem iPhone (ca. 126×37 pt): kompakt, nicht breit gezogen
    @Published var closed = CGSize(width: 132, height: 32)
    @Published var openMusic = CGSize(width: 368, height: 176)
    @Published var openShelf = CGSize(width: 332, height: 150)

    let media = MediaController()
    let awake = Awake()
    let system = SystemMonitor()
    let audio = AudioManager()
    let display = DisplayManager()
    let keyboard = KeyboardBacklightManager()
    let notes = NotificationManager()
    let indicators = IndicatorManager()

    // Animierte Geometrie der Insel: bewusst selbst gefahren, damit das Öffnen
    // nicht von einer impliziten Layout-Animation abhängt (kein Hänger, kein Aufspringen).
    @Published var animW: CGFloat = 0
    @Published var animH: CGFloat = 0
    @Published var pop: CGFloat = 0     // Wobble 0…1
    private var popItem: DispatchWorkItem?
    private var ready = false
    private var bag = Set<AnyCancellable>()

    init() {
        // Live-Umschaltung ändert die Höhe der Insel (Leiste fällt weg)
        media.$isLive.dropFirst().sink { [weak self] _ in self?.syncSize() }.store(in: &bag)
        media.$playing.dropFirst().sink { [weak self] playing in
            guard let self else { return }
            // Musik zu Ende: Der Mediaplayer bleibt stehen, solange die Insel offen
            // ist. Erst beim nächsten Öffnen entscheidet der Status neu – sonst wäre
            // die Seite beim Pausieren sofort weg.
            if !playing, self.page == .music, !self.expanded {
                withAnimation(islandPageSpring) { self.page = .shelf }
            }
            self.syncSize()
        }.store(in: &bag)
        $mediaHidden.dropFirst().sink { [weak self] _ in self?.syncSize() }.store(in: &bag)
        // Änderungen der Module als eine Aktualisierung an die Insel weiterreichen
        for obj in [system.objectWillChange, audio.objectWillChange, display.objectWillChange,
                    keyboard.objectWillChange, notes.objectWillChange,
                    indicators.objectWillChange, awake.objectWillChange, alerts.objectWillChange] {
            obj.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        }
        system.battery.notify = notes
        awake.notify = notes
        wireAlerts()
    }

    // MARK: Live-Alerts verdrahten

    /// Meldung anzeigen – ist die Insel schon offen, nur als kleiner Hinweis,
    /// damit sie nicht die Seite übernimmt.
    private func liveAlert(_ a: LiveAlert) {
        if expanded, alerts.current == nil {
            notes.show(.info, a.title, a.subtitle)
        } else {
            alerts.push(a)
        }
    }

    private func wireAlerts() {
        bluetoothWatcher.start()

        // Insel aufspringen lassen und danach in den vorherigen Zustand zurück
        alerts.onChange = { [weak self] started in
            guard let self else { return }
            if started {
                self.alertWasExpanded = self.expanded
                if !self.expanded { self.apply(true) }
            } else if !self.alertWasExpanded {
                self.apply(false)
            }
            self.syncSize()
        }

        // Namen über die Adresse nachschlagen, wenn IOBluetooth keinen liefert
        bluetoothWatcher.nameResolver = { [weak self] addr in
            guard let self, let addr else { return nil }
            if let d = self.system.bluetooth.devices.first(where: { $0.address == addr }) { return d.name }
            DispatchQueue.main.async { self.system.bluetooth.refresh(force: true) }
            return nil
        }

        // Bluetooth: sofortige Ereignisse von IOBluetooth
        bluetoothWatcher.onEvent = { [weak self] connected, name, symbol, tint in
            guard let self else { return }
            guard Date().timeIntervalSince(self.startedAt) > 2 else { return }
            let level = self.system.bluetooth.devices.first { $0.name == name }?.mainLevel
            self.liveAlert(LiveAlert(kind: .device,
                                       symbol: symbol,
                                       title: name,
                                       subtitle: connected ? "Verbunden" : "Getrennt",
                                       battery: connected ? level : nil,
                                       tint: tint))
            self.system.bluetooth.refresh(force: true)
        }

        // Bluetooth: Rückfallweg über die Geräteliste (falls IOBluetooth nichts meldet)
        system.bluetooth.$devices.dropFirst().sink { [weak self] devices in
            guard let self else { return }
            let now = Set(devices.filter(\.connected).map(\.name))
            guard self.sawInitialDevices else {
                self.sawInitialDevices = true
                self.lastConnected = now
                return
            }
            for d in devices where d.connected && !self.lastConnected.contains(d.name) {
                self.liveAlert(LiveAlert(kind: .device, symbol: d.symbol, title: d.name,
                                           subtitle: "Verbunden", battery: d.mainLevel, tint: .white))
            }
            for name in self.lastConnected.subtracting(now) {
                self.liveAlert(LiveAlert(kind: .device,
                                           symbol: "dot.radiowaves.left.and.right",
                                           title: name, subtitle: "Getrennt", tint: .white))
            }
            self.lastConnected = now
        }.store(in: &bag)

        // Netzteil angeschlossen
        system.battery.$charging.dropFirst().sink { [weak self] charging in
            guard let self, charging else { return }
            self.liveAlert(LiveAlert(kind: .charging, symbol: "bolt.fill",
                                       title: "Netzteil angeschlossen",
                                       subtitle: "Akku \(self.system.battery.level) %",
                                       tint: .green))
        }.store(in: &bag)

        // Akku fast leer (einmal pro Entladevorgang)
        system.battery.$level.dropFirst().sink { [weak self] level in
            guard let self else { return }
            if level <= 20, !self.system.battery.charging {
                guard !self.lowWarned else { return }
                self.lowWarned = true
                self.liveAlert(LiveAlert(kind: .lowBattery,
                                           symbol: "battery.25",
                                           title: "Akku fast leer",
                                           subtitle: "Noch \(level) %",
                                           battery: level,
                                           tint: .orange))
            } else if level > 25 || self.system.battery.charging {
                self.lowWarned = false
            }
        }.store(in: &bag)

        // Eingehende Mitteilungen (braucht die Freigabe „Bedienungshilfen")
        notificationWatcher.onEvent = { [weak self] title, body in
            guard let self, !title.isEmpty else { return }
            self.liveAlert(LiveAlert(kind: .message, symbol: "bell.badge.fill",
                                       title: title, subtitle: body, tint: .white))
        }
        notificationWatcher.start()
    }

    /// Live-Radio hat keine Fortschrittsleiste – die Insel ist dann genau um deren
    /// Höhe kleiner und sitzt entsprechend höher, sonst wie beim normalen Player.
    var cur: CGSize {
        if alerts.current != nil { return alertSize }
        switch page {
        case .music:
            return media.isLive
                ? CGSize(width: openMusic.width, height: openMusic.height - 40)
                : openMusic
        case .shelf:
            return openShelf
        }
    }
    /// Zugeklappt immer dieselbe Pille – laufende Wiedergabe macht die Insel nicht breiter.
    var target: CGSize { expanded ? cur : closed }
    var hovering = false
    /// Ein Drag läuft, solange der Drag-Pasteboard Inhalt hat. Der Pasteboard ist die
    /// verlässliche Quelle: bei einer Drag-Session kommt das mouseUp nicht immer an.
    var dragFlag = false
    var dragActive: Bool {
        guard dragFlag else { return false }
        return !(NSPasteboard(name: .drag).types?.isEmpty ?? true)
    }
    var holdUntil = Date.distantPast
    private var collapseItem: DispatchWorkItem?

    /// Die Insel ist eine frei schwebende, rundum abgerundete Pille – kein Notch-Ausschnitt:
    /// zugeklappt sitzt sie klein in der Statusleiste, aufgeklappt wächst sie von dort nach unten.
    func configure(_ s: NSScreen) {
        let t = s.safeAreaInsets.top
        let bar = max(23, s.frame.maxY - s.visibleFrame.maxY)
        notch = t > 0
        // Notch: knapp darunter (die Kamera-Aussparung würde die Pille sonst zerschneiden).
        // Sonst: mittig in der Menüleiste, damit sie nicht darunter heraus hängt.
        closed = CGSize(width: 132, height: t > 0 ? 36 : 32)
        // Gleicher Abstand nach oben wie innen – auf jedem Display derselbe Wert
        topInset = t > 0 ? t + 5 : 4
        openMusic = CGSize(width: 368, height: 176)
        openShelf = CGSize(width: 332, height: 150)
        ready = true
        popItem?.cancel()
        pop = 0
        syncSize(animated: false)
    }

    /// Größe in einem Zug animieren: Breite und Höhe laufen im selben Spring und im
    /// selben Transaction-Schritt, damit die Form gleichmäßig auf- und zugeht.
    func syncSize(_ animation: Animation = islandOpenSpring, animated: Bool = true) {
        let t = target
        guard animated, ready else {
            animW = t.width
            animH = t.height
            return
        }
        withAnimation(animation) {
            animW = t.width
            animH = t.height
        }
    }

    /// Aufklappen mit versetzten Federn: Breite führt, Höhe zieht nach.
    private func syncSizeOpen() {
        let t = target
        guard ready else {
            animW = t.width
            animH = t.height
            return
        }
        withAnimation(.spring(duration: 0.30, bounce: Model.openBounce * 0.6)) { animW = t.width }
        withAnimation(.spring(duration: 0.40, bounce: min(1, Model.openBounce * 1.2))) { animH = t.height }
    }

    /// Wobble beim Hover: kurz nach außen federn und mit leichtem Nachschwingen zurück.
    /// Läuft über die Geometrie (nicht über scaleEffect), damit Text und Cover nicht verzerren.
    func wobble() {
        guard !expanded else { return }
        popItem?.cancel()
        withAnimation(.spring(response: 0.18, dampingFraction: 0.9)) { pop = 1 }
        let item = DispatchWorkItem { withAnimation(islandWobbleSpring) { self.pop = 0 } }
        popItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: item)
    }

    /// Hover: nur Wobble-Effekt, die Insel öffnet sich erst per Klick
    func hoverChanged(_ h: Bool) {
        hovering = h
        if h {
            collapseItem?.cancel()
            if !expanded && !dragActive { wobble() }
        } else {
            setExpanded(false)
        }
    }

    func openByClick() {
        // Eine laufende Meldung weicht dem, was der Nutzer will
        if alerts.current != nil { alerts.clear() }
        guard !expanded else { return }
        // Läuft Musik, ist der Mediaplayer die Seite, die beim Öffnen erscheint
        page = media.playing ? .music : .shelf
        setExpanded(true)
    }

    /// Musik-Anzeige ein-/ausblenden – ausgelöst durch Klick auf die Wellenform.
    func toggleMedia() {
        withAnimation(.easeInOut(duration: 0.18)) { mediaHidden.toggle() }
    }

    /// Direkt auf dem Dateien-Screen aufgehen – auch wenn die Insel schon offen ist.
    func showShelf() {
        if page != .shelf {
            dir = order(.shelf) > order(page) ? 1 : -1
            if expanded {
                pageSwitching = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.pageSwitching = false
                }
            }
            withAnimation(islandPageSpring) { page = .shelf }
        }
        setExpanded(true)
        syncSize()
    }

    /// Wird beim Start eines Drags aufgerufen: Insel aufgehen lassen und Dateien zeigen.
    func beginDrag() {
        guard !dragFlag else { return }
        dragFlag = true
        dragLog("Drag erkannt")
        showShelf()
    }

    func endDrag() {
        guard dragFlag else { return }
        dragFlag = false
        dragLog("Drag beendet")
    }

    /// Kurzes Protokoll der Drag-Erkennung (hilft, wenn eine Geste nicht greift).
    func dragLog(_ msg: String) {
        let url = URL(fileURLWithPath: "/tmp/notchy-drag.log")
        guard let data = "\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n".data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    func goTo(_ p: Page) {
        guard expanded, p != page else { return }
        dir = order(p) > order(page) ? 1 : -1
        pageSwitching = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pageSwitching = false
        }
        // erst Richtung setzen, im nächsten Zyklus die Seite wechseln (damit die Slide-Richtung stimmt)
        DispatchQueue.main.async {
            withAnimation(islandPageSpring) { self.page = p }
            self.syncSize()
        }
    }

    func nextPage() { step(1) }

    private func order(_ p: Page) -> Int {
        switch p {
        case .music: return 0
        case .shelf: return 1
        }
    }

    /// Eine Seite weiter (-1 = zurück)
    func step(_ delta: Int) {
        let pages: [Page] = [.music, .shelf]
        let i = order(page) + delta
        guard pages.indices.contains(i) else { return }
        goTo(pages[i])
    }

    /// Sofort zumachen (Klick in die obere Fläche oder Wisch nach oben)
    func close() {
        collapseItem?.cancel()
        holdUntil = .distantPast
        apply(false)
    }

    /// Wisch nach unten: aufklappen (wie ein Klick)
    func openBySwipe() {
        guard !expanded else { return }
        openByClick()
    }

    /// Wisch nach oben: zumachen
    func closeBySwipe() {
        guard expanded else { return }
        close()
    }

    func setExpanded(_ v: Bool) {
        collapseItem?.cancel()
        if v { apply(true); return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if Date() < self.holdUntil || self.dragFlag { self.setExpanded(false) } else { self.apply(false) }
        }
        collapseItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func apply(_ v: Bool) {
        guard v != expanded else { return }
        let a = v ? Animation.spring(duration: 0.45, bounce: Model.openBounce)
                  : Animation.spring(duration: 0.34, bounce: Model.closeBounce)
        if v {
            popItem?.cancel()
            withAnimation(a) { pop = 0 }
        }
        withAnimation(a) { expanded = v }
        if v { syncSizeOpen() } else { syncSize(a) }
    }

    func add(_ url: URL) {
        guard !files.contains(url) else { return }
        files.append(url)
    }

    func load(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
        endDrag()
        var urls: [URL] = []
        let g = DispatchGroup()
        for p in providers {
            g.enter()
            let finish: (URL?) -> Void = { url in
                DispatchQueue.main.async {
                    if let url { urls.append(url) }
                    g.leave()
                }
            }
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in finish(url) }
            } else {
                p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    var url: URL?
                    if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                    else if let u = item as? URL { url = u }
                    else if let s = item as? String { url = URL(fileURLWithPath: s) }
                    finish(url)
                }
            }
        }
        g.notify(queue: .main) { done(urls) }
    }

    func airdrop(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSSharingService(named: .sendViaAirDrop)?.perform(withItems: urls)
    }
}

// MARK: - Wach bleiben

final class Awake: ObservableObject {
    struct Choice: Identifiable {
        let id: Int          // Minuten, 0 = bis von Hand aus
        let label: String
    }
    static let choices: [Choice] = [
        Choice(id: 15, label: "15m"), Choice(id: 30, label: "30m"),
        Choice(id: 60, label: "1h"), Choice(id: 120, label: "2h"),
        Choice(id: 300, label: "5h"), Choice(id: 720, label: "12h"),
        Choice(id: 0, label: "∞"),
    ]

    @Published var active = false
    @Published var choice = 0
    @Published var until: Date? = nil
    @Published var status = "aus"
    @Published var lidClosed = false
    @Published var lidActive = false

    weak var notify: NotificationManager?

    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private let sudoersPath = "/etc/sudoers.d/notchy-keepawake"
    private let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    init() {
        // Diagnose-Protokoll: zeigt, ob Assertion und Deckel-Umschaltung greifen
        try? "".write(to: URL(fileURLWithPath: "/tmp/notchy-awake.log"), atomically: true, encoding: .utf8)
    }

    private func log(_ msg: String) {
        let url = URL(fileURLWithPath: "/tmp/notchy-awake.log")
        guard let data = ("\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n").data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    func toggle(_ minutes: Int) {
        log("Chip \(minutes) getippt (aktiv=\(active), gewählt=\(choice))")
        if active && choice == minutes { stop() } else { start(minutes) }
    }

    func start(_ minutes: Int) {
        release()
        choice = minutes
        active = true
        until = minutes > 0 ? Date().addingTimeInterval(Double(minutes) * 60) : nil
        // Öffentliche API: hält den Systemschlaf zuverlässig fern.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled, .userInitiated],
            reason: "Notchy: Wach bleiben")
        log("start \(minutes) min, activity=\(activity != nil), lid=\(lidClosed)")
        if lidClosed { setLid(disabled: true) }
        notify?.show(.success, "Wach bleiben aktiv", minutes == 0 ? "Unbegrenzt" : fmtDur(Double(minutes) * 60))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        tick()
    }

    func stop() {
        log("stop")
        release()
        active = false
        until = nil
        status = "aus"
        if lidActive { setLid(disabled: false) }
        notify?.show(.info, "Wach bleiben aus")
    }

    func toggleLid() {
        lidClosed.toggle()
        if active { setLid(disabled: lidClosed) }
    }

    private func release() {
        timer?.invalidate()
        timer = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func tick() {
        guard active else { return }
        guard let until else { status = "unbegrenzt"; return }
        let left = until.timeIntervalSinceNow
        if left <= 0 { stop(); return }
        let mins = Int(left) / 60
        status = mins >= 60
            ? "bis \(clock.string(from: until)) · \(mins / 60) h \(mins % 60) min"
            : "bis \(clock.string(from: until)) · \(mins) min"
    }

    /// Deckel-zu-Schlaf abschalten: einmalig eine eng begrenzte
    /// sudo-Regel anlegen (ausschließlich pmset disablesleep), danach passwortlos.
    private func setLid(disabled: Bool) {
        let hasRule = FileManager.default.fileExists(atPath: sudoersPath)
        log("lid \(disabled), eigene Regel vorhanden=\(hasRule)")
        var ok = runPmset(disabled)
        log("sudo -n -> \(ok)")
        if !ok {
            // Noch keine Regel vorhanden: einmal Admin-Dialog, danach nie wieder.
            ensureSudoers()
            ok = runPmset(disabled)
            log("nach Regelanlage: sudo -n -> \(ok)")
        }
        lidActive = disabled && ok
    }

    /// `sudo -n` nutzt eine bereits vorhandene, eng begrenzte Regel;
    /// liefert false, wenn keine existiert – dann wird die eigene angelegt.
    @discardableResult
    private func runPmset(_ disabled: Bool) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/bin/pmset", "disablesleep", disabled ? "1" : "0"]
        let errPipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        do {
            try p.run()
        } catch {
            return false
        }
        p.waitUntilExit()
        if let s = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8),
           !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            log("pmset meldet: \(s.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return p.terminationStatus == 0
    }

    /// Regel erst mit visudo prüfen, dann in einem Admin-Dialog
    /// installieren (/etc/sudoers.d/…, ausschließlich die beiden pmset-Befehle).
    private func ensureSudoers() {
        if FileManager.default.fileExists(atPath: sudoersPath) { return }
        let tmp = "/tmp/notchy-sudoers"
        let line = "\(NSUserName()) ALL=(root) NOPASSWD: /usr/bin/pmset disablesleep 1, /usr/bin/pmset disablesleep 0\n"
        try? line.write(toFile: tmp, atomically: true, encoding: .utf8)

        // 1) Syntax prüfen – bei Fehler nichts installieren
        if !runTool("/usr/sbin/visudo", ["-c", "-f", tmp]) {
            log("visudo: Regel ungültig, Anlage abgebrochen")
            return
        }

        // 2) In einem Admin-Dialog installieren
        let cmd = "mkdir -p /etc/sudoers.d && chmod 0755 /etc/sudoers.d && rm -f \(sudoersPath) && cp \(tmp) \(sudoersPath) && chown root:wheel \(sudoersPath) && chmod 0440 \(sudoersPath)"
        let script = "do shell script \"\(cmd)\" with administrator privileges with prompt \"Notchy darf den Ruhezustand bei geschlossenem Deckel steuern (nur pmset disablesleep).\""
        let ok = runTool("/usr/bin/osascript", ["-e", script])
        log("Regelanlage: \(ok ? "ok" : "abgebrochen oder fehlgeschlagen")")
    }

    @discardableResult
    private func runTool(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return false
        }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

struct SettingsPage: View {
    @ObservedObject var awake: Awake
    @ObservedObject var indicators: IndicatorManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: awake.active ? "bolt.fill" : "moon.zzz.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(awake.active ? Color.green : Color.white.opacity(0.55))
                Text("Wach bleiben")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                Text(awake.status)
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.45))
            }

            HStack(spacing: 6) {
                ForEach(Awake.choices) { c in
                    Button { awake.toggle(c.id) } label: {
                        Text(c.label)
                            .font(.system(size: 10, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(awake.active && awake.choice == c.id ? Color.green.opacity(0.85) : Color.white.opacity(0.12)))
                            .foregroundStyle(.white)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Button { awake.toggleLid() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: awake.lidActive ? "checkmark.circle.fill" : "laptopcomputer")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Deckel zu")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .frame(height: 24)
                    .padding(.horizontal, 9)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(awake.lidClosed ? Color.white.opacity(0.22) : Color.white.opacity(0.1)))
                    .foregroundStyle(.white.opacity(awake.lidClosed ? 0.95 : 0.6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("MacBook bleibt auch bei geschlossenem Deckel wach. macOS fragt dafür nach dem Admin-Passwort.")

                Spacer(minLength: 4)

                if awake.active {
                    Button { awake.stop() } label: {
                        Text("Aus")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(height: 24)
                            .padding(.horizontal, 10)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.1)))
                            .foregroundStyle(.white.opacity(0.8))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            // Anzeige der kleinen Statusindikatoren in der zugeklappten Pille
            HStack(spacing: 5) {
                Text("Anzeige")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.4))
                Spacer(minLength: 4)
                ForEach(IndicatorManager.Kind.allCases) { k in
                    Button { indicators.toggle(k) } label: {
                        Image(systemName: k.symbol)
                            .font(.system(size: 9, weight: .semibold))
                            .frame(width: 22, height: 20)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(indicators.isEnabled(k) ? 0.24 : 0.07)))
                            .foregroundStyle(.white.opacity(indicators.isEnabled(k) ? 0.95 : 0.35))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(k.title)
                }
            }
        }
    }
}

// MARK: - Views

struct Waveform: View {
    var color: Color
    /// Zeitbasis kommt von außen (media.clock) – so läuft die Welle auch in einem
    /// Hintergrund-Panel, in dem SwiftUI Animation-Timelines drosselt.
    var t: Double
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                Capsule().fill(color)
                    .frame(width: 3, height: 4 + 11 * abs(sin(t * 4 + Double(i) * 0.9)))
            }
        }
        .frame(height: 16)
    }
}

struct Chip: View {
    let url: URL
    let remove: () -> Void
    var body: some View {
        VStack(spacing: 3) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable().frame(width: 34, height: 34)
            Text(url.lastPathComponent)
                .font(.system(size: 9)).foregroundStyle(.white.opacity(0.8))
                .lineLimit(1).frame(width: 54)
        }
        .contextMenu {
            Button("Im Finder zeigen") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Entfernen", action: remove)
        }
    }
}

struct IslandView: View {
    @ObservedObject var m: Model
    @ObservedObject var media: MediaController
    /// Verbindet Cover und Wellenform zwischen Pille und geöffneter Insel: die
    /// Elemente gleiten und skalieren, statt aus- und wieder einzufaden.
    @Namespace private var ns

    private var waveT: Double { media.clock.timeIntervalSinceReferenceDate }

    var body: some View {
        let live = media.playing
        // Wobble liegt auf der Geometrie: Breite geht kurz raus, Höhe minimal rein
        // (das Nachfedern der Dynamic Island) – Text und Cover bleiben unverzerrt.
        let w = max(1, m.animW) * (1 + 0.05 * m.pop)
        let h = max(1, m.animH) * (1 - 0.055 * m.pop)
        // Eckenradius wächst mit der Insel: zugeklappt eine Pille, aufgeklappt 32 pt.
        // Aus der animierten Höhe abgeleitet, damit der Radius mitmorpht statt umzuspringen.
        let r: CGFloat = min(44, max(8, m.animH / 2))

        ZStack(alignment: .top) {
            shape(r)
            if m.expanded {
                // Klickfläche oben in der Mitte: schließt die Insel
                Color.clear
                    .frame(width: 140, height: 26)
                    .contentShape(Rectangle())
                    .onTapGesture { m.close() }
            } else if let t = m.notes.items.first {
                // Ein Hinweis hat in der Pille Vorrang – wie eine Live-Aktivität der Insel
                HStack(spacing: 6) {
                    Image(systemName: t.kind.symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(t.kind.color)
                    Text(t.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(height: m.closed.height)
                .transition(.opacity)
            } else if live, !m.mediaHidden {
                // Media nur, solange Musik läuft: Cover als Kreis mit exakt dem
                // Radius der Pille (Durchmesser = Pillenhöhe), Wellenform als Schalter.
                HStack(spacing: 6) {
                    coverCircle(m.closed.height - 6)
                        .matchedGeometryEffect(id: "cover", in: ns)
                        .padding(.leading, 3)
                    Spacer(minLength: 4)
                    Button { m.toggleMedia() } label: {
                        Waveform(color: media.tint, t: waveT)
                            .frame(width: 26, height: 26)
                            .matchedGeometryEffect(id: "wave", in: ns)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Musik-Anzeige ausblenden")
                }
                .padding(.trailing, 8)
                .frame(height: m.closed.height)
                .transition(.opacity)
            } else {
                HStack(spacing: 6) {
                    if !compactIndicators.isEmpty {
                        IndicatorStrip(symbols: compactIndicators)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 11)
                .frame(height: m.closed.height)
                .transition(.opacity)
            }
        }
        .frame(width: w, height: h)
        // Inhalt liegt in seiner Endgröße bereit und wird von der wachsenden Insel nur
        // aufgedeckt – so bricht beim Öffnen nichts um und nichts wird gestaucht.
        .overlay(alignment: .top) {
            if let a = m.alerts.current {
                // Kurze Meldung: Icon, Name, Untertitel, optional Akku-Ring
                alertRow(a)
                    .frame(width: m.cur.width, height: m.cur.height, alignment: .top)
                    .transition(.opacity)
            } else if m.expanded {
                // Beim Öffnen wächst die Seite aus der Kapsel (Skalierung von oben);
                // nur beim echten Seitenwechsel schiebt sie seitlich herein.
                let pageTransition: AnyTransition = m.pageSwitching
                    ? slide
                    : .scale(scale: 0.86, anchor: .top).combined(with: .opacity)
                Group {
                    switch m.page {
                    case .music: musicPage.transition(pageTransition)
                    case .shelf: shelfPage.transition(pageTransition)
                    }
                }
                // Gleicher Innenabstand an allen vier Seiten (18 pt), damit die
                // Kacheln nicht erst auf Höhe der Menüleiste beginnen
                .padding(.top, 18)
                .padding(.horizontal, 18)
                .padding(.bottom, 18)
                .frame(width: m.cur.width, height: m.cur.height, alignment: .top)
                // Aus der Insel heraus wachsen statt stumpf einzublenden
                .transition(.scale(scale: 0.92, anchor: .top).combined(with: .opacity))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { m.openByClick() }
        .overlay(alignment: .bottom) {
            if m.expanded, !m.dragActive, let t = m.notes.items.first {
                ToastBanner(toast: t) { m.notes.dismiss(t.id) }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(islandOpenSpring, value: m.notes.items.first?.id)
        .contextMenu {
            // Wach bleiben bleibt erreichbar, auch ohne eigene Seite
            Button(m.mediaHidden ? "Musik-Anzeige einblenden" : "Musik-Anzeige ausblenden") {
                m.toggleMedia()
            }
            Menu("Wach bleiben") {
                ForEach(Awake.choices) { c in
                    Button(m.awake.active && m.awake.choice == c.id ? "\(c.label) ✓" : c.label) {
                        m.awake.toggle(c.id)
                    }
                }
                if m.awake.active {
                    Divider()
                    Button("Ausschalten") { m.awake.stop() }
                }
            }
            Button("Liste leeren") { m.files.removeAll() }
            Button("Notchy beenden") { NSApp.terminate(nil) }
        }
        .animation(islandOpenSpring, value: live)
        .padding(.top, m.topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Zeile für eine kurze Meldung (Live-Alert): Icon, Name, Untertitel, Akku-Ring.
    func alertRow(_ a: LiveAlert) -> some View {
        HStack(spacing: 10) {
            Image(systemName: a.symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(a.tint)
                .symbolEffect(.bounce, value: a.id)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(a.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(a.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let b = a.battery { BatteryRing(level: b) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    var slide: AnyTransition {
        m.dir > 0
            ? .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                          removal: .move(edge: .leading).combined(with: .opacity))
            : .asymmetric(insertion: .move(edge: .leading).combined(with: .opacity),
                          removal: .move(edge: .trailing).combined(with: .opacity))
    }

    /// Schwarze Fläche mit feinem Glasrand – der Rand gibt der Insel die typische
    /// Dynamic-Island-Kante, statt nur als flaches schwarzes Rechteck zu wirken.
    func shape(_ r: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: r, style: .continuous)
            .fill(.black)
            .overlay {
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
            }
    }

    // MARK: Seite 1: Musik (wie Apple)

    var musicPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Group {
                    if let art = media.art { Image(nsImage: art).resizable().scaledToFill() }
                    else { Image(systemName: "music.note").font(.system(size: 22)).foregroundStyle(.white.opacity(0.6)) }
                }
                .frame(width: 56, height: 56)
                .background(Color.white.opacity(0.1))
                // Radius wie beim Gehäuse: 32 − 18 pt Innenabstand = 14
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .matchedGeometryEffect(id: "cover", in: ns)
                VStack(alignment: .leading, spacing: 3) {
                    Text(media.app == nil ? "Keine Wiedergabe" : media.title)
                        .font(.system(size: 16, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                    Text(media.app == nil ? "Spotify oder Musik starten" : media.artist)
                        .font(.system(size: 13)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
                .padding(.top, 2)
                Spacer(minLength: 8)
                if media.playing {
                    // Schaltet nur die Anzeige der zugeklappten Pille um
                    Button { m.toggleMedia() } label: {
                        // Deaktiviert: ausgegraut mit Strich quer durch, damit der
                        // Zustand sofort erkennbar ist
                        Group {
                            if m.mediaHidden {
                                ZStack {
                                    Waveform(color: .white.opacity(0.25), t: 0)
                                    Rectangle()
                                        .fill(Color.white.opacity(0.55))
                                        .frame(width: 20, height: 1.2)
                                        .rotationEffect(.degrees(-40))
                                }
                            } else {
                                Waveform(color: media.tint, t: waveT)
                            }
                        }
                        .frame(width: 26, height: 24)
                        .matchedGeometryEffect(id: "wave", in: ns)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(m.mediaHidden ? "Cover und Animation in der Pille zeigen" : "Cover und Animation in der Pille ausblenden")
                }
            }
            if !media.isLive, media.duration > 1 {
                Spacer(minLength: 6)
                progress.transition(.opacity)
                Spacer(minLength: 6)
                controlsRow
            } else {
                Spacer(minLength: 4)
                controlsRow
                Spacer(minLength: 4)
            }
        }
    }

    /// Stern links, Transport exakt mittig, Ausgabewahl rechts – wie in der Vorlage.
    var likeButton: some View {
        Button { media.toggleLike() } label: {
            Image(systemName: media.liked ? "star.fill" : "star")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(media.app == "Music" ? 0.9 : 0.28))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(media.app != "Music")
        .help(media.app == "Music" ? "Titel favorisieren" : "Favoriten nur mit Apple Music")
    }

    var controlsRow: some View {
        // Nur hier vorhandene Knöpfe kommen sanft aus der Mitte
        controlsBody
            .transition(.scale(scale: 0.7).combined(with: .opacity))
    }

    var controlsBody: some View {
        ZStack {
            HStack(spacing: 26) {
                ctl("backward.fill", 19) { if !media.isLive { media.send("previous track") } }
                    .opacity(media.isLive ? 0.25 : 1)
                ctl(media.isLive ? "stop.fill" : (media.playing ? "pause.fill" : "play.fill"), 29) {
                    if media.isLive { media.stopPlayback() } else { media.send("playpause") }
                }
                ctl("forward.fill", 19) { if !media.isLive { media.send("next track") } }
                    .opacity(media.isLive ? 0.25 : 1)
            }
            HStack {
                likeButton
                Spacer(minLength: 0)
                outputButton
            }
        }
        .opacity(media.app == nil ? 0.3 : 1)
    }

    /// Runde Ausgabewahl rechts – wie das Kreissymbol in der Vorlage.
    var outputButton: some View {
        Menu {
            if m.audio.outputs.isEmpty {
                Text("Keine Ausgabe")
            } else {
                ForEach(m.audio.outputs) { d in
                    Button(d.name) { m.audio.select(d) }
                }
            }
        } label: {
            Image(systemName: "airplayaudio")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 30, height: 30)
                .background(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    @ViewBuilder
    var progress: some View {
        // Live-Streams (Apple-Music-Radio o. Ae.) haben weder Dauer noch Position:
        // dort gibt es keinen Balken, sondern ein LIVE-Zeichen wie in Music.
        let d = media.duration
        if d > 1 {
            let pos = min(d, max(0, media.position + (media.playing ? media.clock.timeIntervalSince(media.stamp) : 0)))
            VStack(spacing: 3) {
            GeometryReader { g in
                let w = max(1, g.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.2))
                    Capsule().fill(Color.white.opacity(0.92))
                        .frame(width: w * CGFloat(min(1, max(0, pos / d))))
                }
                .frame(height: 4)
                .frame(maxHeight: .infinity)          // ganze Höhe als Greiffläche
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in media.scrub(to: Double(v.location.x / w)) }
                        .onEnded { v in
                            media.seek(Double(min(1, max(0, v.location.x / w))) * d)
                        }
                )
            }
            .frame(height: 12)
            HStack {
                Text(fmt(pos))
                Spacer()
                Text("-" + fmt(d - pos))
            }
            .font(.system(size: 9, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.45))
        }
        }
    }

    func ctl(_ icon: String, _ size: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size)).foregroundStyle(.white).frame(width: 36, height: 32)
        }
        .buttonStyle(.plain)
    }

    // MARK: Seite 2: AirDrop (1/3) + Dateien (2/3)

    func zoneBinding(_ z: Zone) -> Binding<Bool> {
        Binding(get: { m.zone == z },
                set: { on in if on { m.zone = z } else if m.zone == z { m.zone = nil } })
    }

    /// Kleine Zustandsanzeigen für die zugeklappte Pille (nur echte Zustände).
    private var compactIndicators: [(String, Color)] {
        var out: [(String, Color)] = []
        if m.indicators.isEnabled(.awake), m.awake.active {
            out.append((IndicatorManager.Kind.awake.symbol, .green))
        }
        if m.indicators.isEnabled(.shelf), !m.files.isEmpty {
            out.append((IndicatorManager.Kind.shelf.symbol, .white))
        }
        if m.indicators.isEnabled(.airpods), m.system.bluetooth.airpods != nil {
            out.append((IndicatorManager.Kind.airpods.symbol, .white))
        }
        if m.indicators.isEnabled(.charging), m.system.battery.charging {
            out.append((IndicatorManager.Kind.charging.symbol, .green))
        }
        return out
    }

    /// Runde Cover-Fläche; der Durchmesser bestimmt den Radius (Kreis).
    @ViewBuilder
    func coverCircle(_ d: CGFloat) -> some View {
        Group {
            if let art = media.art {
                Image(nsImage: art).resizable().scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: d * 0.38, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(width: d, height: d)
        .clipShape(Circle())
        // schwarzer Rand: der Kreis sitzt eingerückt in der Pille, nicht bündig
        .overlay(Circle().strokeBorder(Color.black.opacity(0.9), lineWidth: 1.5))
    }

    var shelfPage: some View {
        let total = m.openShelf.width - 36 - 8
        return VStack(spacing: 8) {
            HStack(spacing: 8) {
            // AirDrop
            VStack(spacing: 6) {
                Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 24))
                Text("AirDrop").font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.white)
            .frame(width: total / 3)
            .frame(maxHeight: .infinity)
            // Squircle (stetige Rundung) wie die Dynamic Island: 44 − 18 pt Innenabstand = 26
            .background(RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(m.zone == .airdrop ? Color.blue.opacity(0.7) : Color.white.opacity(0.12)))
            .onTapGesture { m.airdrop(m.files) }


            // Dateien
            ZStack {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(m.zone == .files ? Color.white.opacity(0.28) : Color.white.opacity(0.12))
                if m.files.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 24))
                        Text("Dateien").font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.75))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(m.files, id: \.self) { url in
                                Chip(url: url) { m.files.removeAll { $0 == url } }
                                    .onDrag {
                                        m.holdUntil = Date().addingTimeInterval(4)
                                        return NSItemProvider(contentsOf: url) ?? NSItemProvider()
                                    }
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .frame(width: total * 2 / 3)
            .frame(maxHeight: .infinity)

            }
        }
    }
}

// MARK: - App

final class ClickHost<Content: View>: NSHostingView<Content> {
    var onScroll: ((NSEvent) -> Bool)?
    var onClick: (() -> Void)?
    var onSwipe: ((NSEvent) -> Void)?
    var onDragEnter: (() -> Void)?
    var onDragExit: (() -> Void)?
    var onFileDrop: (([URL]) -> Bool)?
    /// Sichtbare Insel in Bildschirmkoordinaten – Begrenzung des Drop-Bereichs.
    var dropRect: (() -> NSRect)?

    /// Protokoll der Drop-Kette (Diagnose für echte Drags).
    private func dropLog(_ msg: String) {
        let url = URL(fileURLWithPath: "/tmp/notchy-drag.log")
        guard let data = "\(Date().formatted(date: .omitted, time: .standard)) drop: \(msg)\n".data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Die Insel selbst ist das Drop-Ziel (AppKit-Destination) – ausschließlich
        // für Dateien. Texttypen bleiben unregistriert, damit markierter Text
        // niemals als Drop zählt.
        registerForDraggedTypes([.fileURL,
                                 NSPasteboard.PasteboardType("NSFilenamesPboardType")])
    }

    // MARK: Drag & Drop (NSDraggingDestination)

    /// Nur Dateien, nur auf der sichtbaren Insel und nie ein Drag aus der App
    /// selbst. Das Fenster ist größer als die Insel (Platz für die Animation),
    /// deshalb entscheidet der Trefferpunkt, nicht die Fensterfläche.
    private func acceptsDrag(_ sender: NSDraggingInfo) -> Bool {
        guard sender.draggingSource == nil else { return false }
        let t = sender.draggingPasteboard.types ?? []
        guard t.contains(.fileURL)
                || t.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType")) else { return false }
        guard let rect = dropRect?() else { return true }
        let p = window?.convertPoint(toScreen: sender.draggingLocation) ?? .zero
        return rect.contains(p)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let ok = acceptsDrag(sender)
        dropLog("enter ok=\(ok) types=\((sender.draggingPasteboard.types ?? []).map(\.rawValue))")
        guard ok else { return [] }
        onDragEnter?()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsDrag(sender) ? .copy : []
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let ok = acceptsDrag(sender)
        dropLog("prepare ok=\(ok)")
        return ok
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropLog("perform")
        guard acceptsDrag(sender) else { dropLog("perform abgelehnt"); return false }
        let pb = sender.draggingPasteboard
        var urls: [URL] = []
        if let list = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [NSURL] {
            urls = list.map { $0 as URL }
        }
        // Ältere Quellen (z. B. Finder-Sonderfälle) liefern noch Dateinamen
        if urls.isEmpty, let names = pb.propertyList(forType: .init("NSFilenamesPboardType")) as? [String] {
            urls = names.map { URL(fileURLWithPath: $0) }
        }
        if urls.isEmpty, let s = pb.string(forType: .string) {
            let u = URL(fileURLWithPath: s)
            if FileManager.default.fileExists(atPath: u.path) { urls = [u] }
        }
        return onFileDrop?(urls) ?? false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        dropLog("conclude")
        onDragExit?()
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropLog("exited")
        onDragExit?()
    }

    /// Klick kommt sofort beim Mausdruck an (keine Gestenerkennung dazwischen),
    /// dadurch öffnet die Insel ohne Verzögerung.
    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if onScroll?(event) == true { return }
        super.scrollWheel(with: event)
    }

    /// Drei-Finger-Wischen („zwischen Seiten wischen") zusätzlich unterstützen
    override func swipe(with event: NSEvent) {
        onSwipe?(event)
        super.swipe(with: event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var panel: NSPanel!
    var tick: Timer?
    var dragTick = 0
    var dragEmptyTicks = 0
    var downPoint: NSPoint? = nil
    var downAt = Date.distantPast
    var seenChange = -1        // Pasteboard-Stand aus dem letzten Ruhezustand
    var pressChange = -1       // derselbe Stand, gemerkt beim Mausdruck
    var hiddenForFullscreen = false
    var fsTick = 0
    var wheelAcc: CGFloat = 0
    var lastWheelStep = Date.distantPast
    var wheelLastEvent = Date.distantPast   // Zeitpunkt des letzten Scroll-Ereignisses
    var wheelConsumed = false               // diese Drehung hat schon umgeschaltet
    var swipeAcc: CGFloat = 0
    var swipeVAcc: CGFloat = 0
    var swipeAxis = 0        // 0 = noch nicht entschieden, 1 = waagerecht, 2 = senkrecht
    var swipeDone = false

    func screen() -> NSScreen {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.screens[0]
    }

    /// Das Fenster ist immer gleich groß (kein Resize = keine Ruckler), nur die Insel darin animiert.
    func fixedFrame() -> NSRect {
        let s = screen()
        let m = model
        let sizes = [m.openMusic, m.openShelf]
        let w = max(sizes.map(\.width).max() ?? m.closed.width, m.closed.width) + 40
        let h = (sizes.map(\.height).max() ?? m.openMusic.height) + m.topInset + 10
        return NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h)
    }

    /// Bereich, in dem die Insel gerade sichtbar ist (Bildschirmkoordinaten)
    func hitRect() -> NSRect {
        let s = screen()
        let m = model
        let size = m.expanded ? m.cur : m.closed
        let w = size.width + 16
        let h = size.height + m.topInset + 8
        return NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h, width: w, height: h)
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        model.configure(screen())
        panel = NSPanel(contentRect: fixedFrame(),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        // Über der Menüleiste (deren Fenster liegt auf Ebene 24), damit die Insel
        // wie eine Dynamic Island darüber schwebt und nicht darunter beginnt.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 10)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let host = ClickHost(rootView: IslandView(m: model, media: model.media))
        host.sizingOptions = []
        host.onScroll = { [weak self] e in self?.handleScroll(e) ?? false }
        host.onSwipe = { [weak self] e in self?.handleSwipe(e) }
        host.onClick = { [weak self] in self?.model.openByClick() }
        host.onDragEnter = { [weak self] in
            guard let self else { return }
            self.panel.ignoresMouseEvents = false
            self.model.beginDrag()
        }
        host.onDragExit = { [weak self] in self?.model.endDrag() }
        host.dropRect = { [weak self] in self?.hitRect() ?? .zero }
        host.onFileDrop = { [weak self] urls in
            guard let self, !urls.isEmpty else { return false }
            urls.forEach { self.model.add($0) }
            self.model.endDrag()
            return true
        }
        panel.contentView = host
        panel.orderFrontRegardless()

        // Maus-Position beobachten: Hover/Wobble + Klicks nur auf der Insel annehmen,
        // sonst klickt man durch das (unsichtbare) Fenster hindurch.
        tick = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.mouseTick() }
        RunLoop.main.add(tick!, forMode: .common)

        // Zweiter Weg fürs Mausrad: erreicht ein Scroll-Ereignis das Panel nicht
        // (weil es in dem Moment klickdurchlässig ist), greift dieser Monitor –
        // aber nur, solange der Zeiger auf der Insel steht, damit nichts anderes
        // am Scrollen gehindert wird.
        _ = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
            guard let self, self.hitRect().contains(NSEvent.mouseLocation) else { return }
            if !e.hasPreciseScrollingDeltas {
            }
            _ = self.handleScroll(e)
        }

        // Datei-Drags erkennt ausschließlich `pollDrag` im Maus-Takt. Ein
        // zusätzlicher globaler Maus-Monitor hat zuvor jeden Drag mit Inhalt –
        // auch markierten Text – als Datei-Drag gewertet und die Insel geöffnet.

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.model.configure(self.screen())
            self.panel.setFrame(self.fixedFrame(), display: true)
        }
    }

    func mouseTick() {
        // Vollbild-Apps: Insel ausblenden (ca. zweimal pro Sekunde geprüft)
        fsTick &+= 1
        if fsTick % 30 == 0 { updateFullscreen() }
        guard !hiddenForFullscreen else { return }

        // Während eines Drags muss das Fenster Ereignisse annehmen, sonst erreicht
        // der Drop die Insel nie (AppKit bricht das Drag-Tracking sonst ab).
        if model.dragFlag {
            if panel.ignoresMouseEvents { panel.ignoresMouseEvents = false }
        } else {
            let inside = hitRect().contains(NSEvent.mouseLocation)
            if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
            if inside != model.hovering { model.hoverChanged(inside) }
        }
        // Drag-Erkennung über den Drag-Pasteboard: unabhängig von globalen
        // Event-Monitoren (die Events am eigenen Panel verpassen) und ohne Freigabe.
        dragTick &+= 1
        if dragTick % 3 == 0 { pollDrag() }
    }

    /// Drag-Erkennung ohne Sonderfreigaben. Zwei unabhängige Wege:
    /// 1. der Drag-Pasteboard führt **Datei-URLs** → sofort,
    /// 2. sonst der globale Mauszustand: Taste gedrückt und mehr als 40 pt gezogen,
    ///    aber nur wenn die vorderste App der Finder ist.
    /// Text- und Bild-Drags bleiben bewusst außen vor: markierter Text wandert
    /// ebenfalls über den Drag-Pasteboard und hat die Insel sonst bei jedem
    /// Markieren aufgehen lassen.
    func pollDrag() {
        let down = (NSEvent.pressedMouseButtons & 1) != 0
        let pb = NSPasteboard(name: .drag)

        // 1) Läuft schon ein Drag? Dann zählt nur noch die Maustaste – der
        //    Drag-Pasteboard kann seinen Inhalt nach dem Loslassen behalten und
        //    hat die Insel zuvor dauerhaft „offen" gehalten.
        if model.dragFlag {
            if down {
                dragEmptyTicks = 0
                return
            }
            dragEmptyTicks += 1
            if dragEmptyTicks >= 2 {
                dragEmptyTicks = 0
                model.endDrag()
                if !model.hovering { model.setExpanded(false) }
            }
            return
        }

        guard down else {
            downPoint = nil
            // In Ruhe mitschreiben, wie das Drag-Pasteboard steht: nur so ist der
            // Stand von *vor* dem Mausdruck bekannt – der Finder schreibt seinen
            // Inhalt schon während des Mausdrucks hinein.
            seenChange = pb.changeCount
            return
        }

        // 2) Start: Position und Quell-App beim Mausdruck merken
        if downPoint == nil {
            downPoint = NSEvent.mouseLocation
            downAt = Date()
            pressChange = seenChange
        }
        guard let start = downPoint else { return }

        let dx = NSEvent.mouseLocation.x - start.x
        let dy = NSEvent.mouseLocation.y - start.y
        let dist = (dx * dx + dy * dy).squareRoot()

        // Eine echte Drag-Sitzung schreibt den Pasteboard-Inhalt *während* des
        // Mausdrucks neu. Ein liegengebliebener Inhalt nach einem früheren Drag
        // ändert den Zähler nicht – ein Klick löst deshalb nichts aus, und der
        // Drag selbst wird sofort erkannt, ohne Wartezeit.
        let types = pb.types ?? []
        let fileDrag = types.contains(.fileURL)
            || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        if fileDrag, pb.changeCount != pressChange {
            model.dragLog("Datei-Drag \(Int(dist)) pt")
            panel.ignoresMouseEvents = false      // Drop-Ziel sofort freigeben
            model.beginDrag()
            return
        }

    }

    /// Läuft die vorderste App im Vollbild? Dann verdeckt sie den oberen Rand und
    /// die Insel hätte dort nichts zu suchen.
    func fullscreenActive() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        // Fensterkoordinaten der Fensterliste haben den Ursprung oben links,
        // NSScreen unten links – deshalb einmal umrechnen.
        let mainH = NSScreen.screens.first?.frame.height ?? 0
        let screens = NSScreen.screens.map { s in
            CGRect(x: s.frame.minX, y: mainH - s.frame.maxY,
                   width: s.frame.width, height: s.frame.height)
        }
        // Jede App zählt, nicht nur die vorderste – aber nur der Bildschirm, auf
        // dem das Fenster liegt. Sonst sähe ein breites Fenster auf dem externen
        // Display „größer als" das interne und würde fälschlich als Vollbild gelten.
        for w in list {
            let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard pid != me else { continue }
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let b = w[kCGWindowBounds as String] as? [String: Any] else { continue }
            let r = CGRect(x: (b["X"] as? NSNumber)?.doubleValue ?? 0,
                           y: (b["Y"] as? NSNumber)?.doubleValue ?? 0,
                           width: (b["Width"] as? NSNumber)?.doubleValue ?? 0,
                           height: (b["Height"] as? NSNumber)?.doubleValue ?? 0)
            guard let s = screens.first(where: { $0.contains(CGPoint(x: r.midX, y: r.midY)) }) else { continue }
            if r.width >= s.width - 4, r.height >= s.height - 4 { return true }
        }
        return false
    }

    func updateFullscreen() {
        let fs = fullscreenActive()
        guard fs != hiddenForFullscreen else { return }
        hiddenForFullscreen = fs
        if fs {
            model.close()
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// Zwei-Finger-Wischen auf dem Trackpad: links/rechts = Seite wechseln,
    /// runter = Insel öffnen, rauf = Insel schließen.
    /// Mit der Maus: Rad runter = öffnen, Rad rauf = schließen;
    /// Shift + Mausrad wechselt die Seite.
    func handleScroll(_ e: NSEvent) -> Bool {
        let d = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY)
            ? e.scrollingDeltaX : e.scrollingDeltaY
        // Ein Trackpad liefert Gesten-Phasen. Viele Mausräder melden dagegen
        // „precise", aber ohne Phasen – die laufen über den Radstoß-Zweig.
        let isGesture = e.hasPreciseScrollingDeltas && !(e.phase.isEmpty && e.momentumPhase.isEmpty)

        // Shift + Rad/Geste: Seite wechseln (nur wenn aufgeklappt)
        if e.modifierFlags.contains(.shift) {
            guard model.expanded, d != 0 else { return false }
            wheelAcc += d
            guard abs(wheelAcc) >= 1 else { return true }
            let dir = wheelAcc < 0 ? 1 : -1
            wheelAcc = 0
            let now = Date()
            if now.timeIntervalSince(lastWheelStep) > 0.18 {
                lastWheelStep = now
                model.step(dir)
            }
            return true
        }

        // Radstoß: schaltet um, unabhängig von der Richtung (die hängt an der
        // System-Einstellung „natürliches Scrollen").
        if !isGesture {
            guard d != 0 else { return false }
            let now = Date()
            // Eine Drehung ist erst vorbei, wenn kurz nichts mehr kommt. Erst danach
            // zählt die nächste – sonst klappt ein durchgehendes Rad sofort wieder zu.
            if now.timeIntervalSince(wheelLastEvent) > 0.28 {
                wheelAcc = 0
                wheelConsumed = false
            }
            wheelLastEvent = now
            guard !wheelConsumed else { return true }

            wheelAcc += d
            guard abs(wheelAcc) >= 3 else { return true }
            wheelAcc = 0
            wheelConsumed = true
            if model.expanded { model.close() } else { model.openByClick() }
            return true
        }

        if e.phase.contains(.began) || e.phase.contains(.mayBegin) { resetSwipe() }
        if e.momentumPhase != [] { return swipeDone } // Nachlauf nicht erneut auswerten

        // In Fingerrichtung umrechnen: positiv = nach rechts bzw. nach unten gewischt
        let dx = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
        let dy = e.isDirectionInvertedFromDevice ? e.scrollingDeltaY : -e.scrollingDeltaY

        if !swipeDone {
            // erst die dominante Achse festlegen, dann nur diese auswerten
            if swipeAxis == 0 {
                guard max(abs(dx), abs(dy)) >= 1 else { return true }
                swipeAxis = abs(dx) > abs(dy) ? 1 : 2
            }
            if swipeAxis == 1 {
                swipeAcc += dx
                if abs(swipeAcc) > 22 {
                    swipeDone = true
                    model.step(swipeAcc < 0 ? 1 : -1)
                }
            } else {
                swipeVAcc += dy
                if abs(swipeVAcc) > 20 {
                    swipeDone = true
                    if swipeVAcc > 0 { model.openBySwipe() } else { model.closeBySwipe() }
                }
            }
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { swipeAcc = 0; swipeVAcc = 0 }
        return true
    }

    /// Drei-Finger-Wischen / Wisch-Geste des Systems (waagerecht = Seite wechseln)
    func handleSwipe(_ e: NSEvent) {
        guard model.expanded, abs(e.deltaX) >= abs(e.deltaY) else { return }
        model.step(e.deltaX < 0 ? 1 : -1)
    }

    func resetSwipe() {
        swipeAcc = 0
        swipeVAcc = 0
        swipeAxis = 0
        swipeDone = false
    }

    func applicationWillTerminate(_ n: Notification) {
        model.awake.stop()
    }
}

// Nur zur Diagnose: Fenster der Mitteilungs-Prozesse ausgeben und beenden.
if CommandLine.arguments.contains("--dump-ax") {
    NotificationWatcher.dumpAX()
    exit(0)
}
// Diagnose: dasselbe fortlaufend mitschreiben (für kurze Banner).
if CommandLine.arguments.contains("--watch-ax") {
    setvbuf(stdout, nil, _IONBF, 0)
    for _ in 0..<900 {
        NotificationWatcher.dumpAX()
        print("----")
        Thread.sleep(forTimeInterval: 0.6)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

app.setActivationPolicy(.accessory)
app.run()
