import SwiftUI

/// Bluetooth signal quality, bucketed from RSSI (dBm) into words and bars.
enum SignalQuality: Int, Comparable {
    case none = 0, weak, fair, good, excellent

    init(rssi: Int?) {
        guard let rssi else { self = .none; return }
        switch rssi {
        case (-60)...: self = .excellent
        case (-70)..<(-60): self = .good
        case (-80)..<(-70): self = .fair
        case (-95)..<(-80): self = .weak
        default: self = .none
        }
    }

    var label: String {
        switch self {
        case .none: "No signal"
        case .weak: "Weak"
        case .fair: "Fair"
        case .good: "Good"
        case .excellent: "Excellent"
        }
    }

    /// Fill level for the variable-value bars symbol.
    var fraction: Double { Double(rawValue) / 4 }

    var color: Color {
        switch self {
        case .none, .weak: .orange
        case .fair: .yellow
        case .good, .excellent: .green
        }
    }

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Four ascending bars drawn to the full height of the surrounding text
/// line (the SF Symbol renders noticeably shorter than the text). Lit bars
/// take the quality color; the rest are dimmed.
struct SignalBars: View {
    let rssi: Int?
    /// Bar area height; scales with Dynamic Type.
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 14

    init(rssi: Int?, height: CGFloat = 14) {
        self.rssi = rssi
        _height = ScaledMetric(wrappedValue: height, relativeTo: .body)
    }

    var body: some View {
        let q = SignalQuality(rssi: rssi)
        let barWidth = max(2, height * 0.22)
        HStack(alignment: .bottom, spacing: barWidth * 0.5) {
            ForEach(1...4, id: \.self) { i in
                RoundedRectangle(cornerRadius: barWidth * 0.3)
                    .fill(i <= q.rawValue ? AnyShapeStyle(q.color) : AnyShapeStyle(.quaternary))
                    .frame(width: barWidth, height: height * CGFloat(i) / 4)
            }
        }
        .frame(height: height, alignment: .bottom)
        .accessibilityElement()
        .accessibilityLabel("Signal \(q.label)")
    }
}

/// Bars plus a word, e.g. "▂▄▆ Good".
struct SignalLabel: View {
    let rssi: Int?

    var body: some View {
        HStack(spacing: 6) {
            SignalBars(rssi: rssi)
            Text(SignalQuality(rssi: rssi).label)
        }
    }
}
