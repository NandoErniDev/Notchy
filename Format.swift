import Foundation

/// Dauer grob in Minuten/Stunden – für Hinweise wie „Wach bleiben: 30 min".
func fmtDur(_ s: Double) -> String {
    guard s.isFinite, s > 0 else { return "0 min" }
    let mins = Int(s / 60)
    if mins < 1 { return "< 1 min" }
    if mins < 60 { return "\(mins) min" }
    let h = mins / 60, m = mins % 60
    return m == 0 ? "\(h) h" : "\(h) h \(m) min"
}
