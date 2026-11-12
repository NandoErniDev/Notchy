import SwiftUI
import Combine

// MARK: - Insel-Benachrichtigungen

enum ToastKind: Equatable {
    case info, success, warning, error

    var symbol: String {
        switch self {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .info: return .white.opacity(0.75)
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    var kind: ToastKind
    var title: String
    var detail: String?
    var sticky: Bool = false
}

/// Sammelt Hinweise der Module und zeigt sie in der Insel. Normale Hinweise
/// verschwinden von selbst, wichtige (`.sticky`) bleiben bis zum Wegtippen.
final class NotificationManager: ObservableObject {
    @Published private(set) var items: [Toast] = []
    private var timers: [UUID: DispatchWorkItem] = [:]
    private let limit = 3

    func show(_ kind: ToastKind, _ title: String, _ detail: String? = nil, sticky: Bool = false) {
        // Gleichen Hinweis nicht doppelt stapeln
        if items.contains(where: { $0.title == title && $0.detail == detail }) { return }
        let toast = Toast(kind: kind, title: title, detail: detail, sticky: sticky)
        items.insert(toast, at: 0)
        if items.count > limit {
            let drop = items.suffix(items.count - limit)
            items.removeLast(items.count - limit)
            drop.forEach { timers[$0.id]?.cancel(); timers[$0.id] = nil }
        }
        guard !sticky else { return }
        let delay: TimeInterval = kind == .warning || kind == .error ? 5.0 : 3.2
        let work = DispatchWorkItem { [weak self] in self?.dismiss(toast.id) }
        timers[toast.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func dismiss(_ id: UUID) {
        timers[id]?.cancel()
        timers[id] = nil
        if items.contains(where: { $0.id == id }) {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
                items.removeAll { $0.id == id }
            }
        }
    }

    func dismissAll() {
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        withAnimation(.easeOut(duration: 0.2)) { items.removeAll() }
    }
}

// MARK: - Statusindikatoren

/// Kleine, dauerhafte Zustandsanzeigen in der zugeklappten Insel.
/// Sichtbarkeit ist konfigurierbar und wird lokal gespeichert.
final class IndicatorManager: ObservableObject {
    enum Kind: String, CaseIterable, Identifiable {
        case awake, coding, shelf, airpods, charging

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .awake: return "bolt.fill"
            case .coding: return "chevron.left.forwardslash.chevron.right"
            case .shelf: return "tray.full.fill"
            case .airpods: return "airpodspro"
            case .charging: return "bolt.batteryblock.fill"
            }
        }

        var title: String {
            switch self {
            case .awake: return "Wach"
            case .coding: return "Coding"
            case .shelf: return "Ablage"
            case .airpods: return "AirPods"
            case .charging: return "Laden"
            }
        }

        var color: Color {
            switch self {
            case .awake: return .green
            case .coding: return .orange
            case .shelf: return .white
            case .airpods: return .white
            case .charging: return .green
            }
        }
    }

    @Published private(set) var enabled: Set<String>
    private let key = "notchy.indicators"

    init() {
        let saved = UserDefaults.standard.stringArray(forKey: key)
        enabled = Set(saved ?? [Kind.awake.rawValue, Kind.coding.rawValue, Kind.shelf.rawValue])
    }

    func isEnabled(_ k: Kind) -> Bool { enabled.contains(k.rawValue) }

    func toggle(_ k: Kind) {
        if enabled.contains(k.rawValue) { enabled.remove(k.rawValue) } else { enabled.insert(k.rawValue) }
        UserDefaults.standard.set(Array(enabled), forKey: key)
    }
}

// MARK: - Darstellung

struct ToastBanner: View {
    let toast: Toast
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.kind.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(toast.kind.color)
            VStack(alignment: .leading, spacing: 1) {
                Text(toast.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let d = toast.detail {
                    Text(d)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if toast.sticky {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.black)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture { close() }
    }
}

/// Kompakte Indikatorleiste für die zugeklappte Pille.
struct IndicatorStrip: View {
    let symbols: [(String, Color)]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(symbols.enumerated()), id: \.offset) { _, item in
                Image(systemName: item.0)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(item.1.opacity(0.9))
            }
        }
        .fixedSize()
    }
}
