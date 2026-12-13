import Foundation

/// Human-readable power for the UI.
///
/// - 0 → "0 W"; under 0.1 W → "<0.1 W"
/// - under 100 W → tenths ("6.4 W", "42.3 W")
/// - 100–999 W → whole watts ("250 W")
/// - 1 kW and up → kilowatts ("1.25 kW"; "12.3 kW" from 10 kW)
///
/// The band is picked after rounding, so 99.96 W reads "100 W" and
/// 999.6 W reads "1.00 kW". Digits follow `locale`.
public func formatPower(milliwatts: UInt64, locale: Locale = .current) -> String {
    let w = Double(milliwatts) / 1000
    func num(_ v: Double, _ digits: Int) -> String {
        v.formatted(.number.precision(.fractionLength(digits))
            .rounded(rule: .toNearestOrAwayFromZero).locale(locale))
    }
    if milliwatts == 0 { return "\(num(0, 0)) W" }
    if w < 0.05 { return "<\(num(0.1, 1)) W" }
    if (w * 10).rounded() / 10 < 100 { return "\(num(w, 1)) W" }
    if w.rounded() < 1000 { return "\(num(w, 0)) W" }
    let kw = w / 1000
    if (kw * 100).rounded() / 100 < 10 { return "\(num(kw, 2)) kW" }
    return "\(num(kw, 1)) kW"
}

public func formatPower(milliwatts: UInt32, locale: Locale = .current) -> String {
    formatPower(milliwatts: UInt64(milliwatts), locale: locale)
}
