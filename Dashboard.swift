import Foundation
import Combine

/// Beschreibt ein Dashboard-Widget (nur Metadaten – die Werte kommen live aus den Managern).
struct WidgetInfo: Identifiable {
    let id: String
    let title: String
    let symbol: String
}

/// Reihenfolge und Sichtbarkeit der Dashboard-Widgets, lokal gespeichert.
final class DashboardStore: ObservableObject {
    static let catalogue: [WidgetInfo] = [
        WidgetInfo(id: "battery", title: "Akku", symbol: "battery.75"),
        WidgetInfo(id: "airpods", title: "AirPods", symbol: "airpodspro"),
        WidgetInfo(id: "watch", title: "Apple Watch", symbol: "applewatch"),
        WidgetInfo(id: "bluetooth", title: "Bluetooth", symbol: "dot.radiowaves.left.and.right"),
        WidgetInfo(id: "wifi", title: "WLAN", symbol: "wifi"),
        WidgetInfo(id: "audio", title: "Audio", symbol: "hifispeaker.fill"),
        WidgetInfo(id: "coding", title: "Coding", symbol: "chevron.left.forwardslash.chevron.right"),
        WidgetInfo(id: "awake", title: "Wach", symbol: "bolt.fill"),
        WidgetInfo(id: "media", title: "Musik", symbol: "music.note"),
        WidgetInfo(id: "shelf", title: "Ablage", symbol: "tray.full"),
    ]

    @Published private(set) var order: [String]
    @Published private(set) var hidden: Set<String>

    private let orderKey = "notchy.dashboard.order"
    private let hiddenKey = "notchy.dashboard.hidden"

    init() {
        let all = DashboardStore.catalogue.map(\.id)
        let saved = (UserDefaults.standard.stringArray(forKey: orderKey) ?? [])
            .filter { all.contains($0) }
        // Neue Widgets (nach einem Update) hinten anhängen, nichts verlieren
        order = saved + all.filter { !saved.contains($0) }
        hidden = Set(UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
    }

    var visible: [WidgetInfo] {
        order.compactMap { id in DashboardStore.catalogue.first { $0.id == id } }
            .filter { !hidden.contains($0.id) }
    }

    var hiddenWidgets: [WidgetInfo] {
        order.compactMap { id in DashboardStore.catalogue.first { $0.id == id } }
            .filter { hidden.contains($0.id) }
    }

    func isHidden(_ id: String) -> Bool { hidden.contains(id) }

    func toggleHidden(_ id: String) {
        if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
        save()
    }

    func move(_ id: String, by delta: Int) {
        guard let i = order.firstIndex(of: id) else { return }
        let j = i + delta
        guard order.indices.contains(j) else { return }
        order.swapAt(i, j)
        save()
    }

    func reset() {
        order = DashboardStore.catalogue.map(\.id)
        hidden = []
        save()
    }

    private func save() {
        UserDefaults.standard.set(order, forKey: orderKey)
        UserDefaults.standard.set(Array(hidden), forKey: hiddenKey)
    }
}
