import SwiftUI
import UIKit

/// Icons a plug can wear. Each is an SF Symbol name; the filled variant is
/// used while the plug is on, when one exists.
enum PlugIcon {
    static let defaultSymbol = "lightbulb"

    static let choices: [(symbol: String, label: String)] = [
        ("lightbulb", "Bulb"),
        ("lamp.desk", "Desk lamp"),
        ("lamp.table", "Table lamp"),
        ("lamp.floor", "Floor lamp"),
        ("lamp.ceiling", "Ceiling light"),
        ("sparkles", "String lights"),
        ("fan", "Fan"),
        ("heater.vertical", "Heater"),
        ("tv", "TV"),
        ("speaker.wave.2", "Speaker"),
        ("desktopcomputer", "Computer"),
        ("cup.and.saucer", "Coffee"),
        ("leaf", "Plant"),
        ("star", "Decoration"),
        ("sun.max", "Grow light"),
        ("powerplug", "Plug"),
    ]

    /// Icons for groups of plugs (rooms and scenes).
    static let groupChoices: [(symbol: String, label: String)] = [
        ("square.grid.2x2", "Group"),
        ("house", "Home"),
        ("sofa", "Living room"),
        ("bed.double", "Bedroom"),
        ("fork.knife", "Kitchen"),
        ("desktopcomputer", "Office"),
        ("tree", "Outdoors"),
        ("car", "Garage"),
        ("moon.stars", "Night"),
        ("sun.max", "Morning"),
        ("lightbulb.2", "Lights"),
        ("party.popper", "Party"),
    ]

    /// The symbol to draw: filled while on, if the symbol has a fill.
    static func symbol(_ base: String, on: Bool) -> String {
        guard on else { return base }
        let filled = base + ".fill"
        return UIImage(systemName: filled) != nil ? filled : base
    }
}

/// The plug's icon, tinted yellow while on.
struct PlugIconView: View {
    let symbol: String
    let isOn: Bool

    var body: some View {
        Image(systemName: PlugIcon.symbol(symbol, on: isOn))
            .foregroundStyle(isOn ? .yellow : .secondary)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// Grid of icons to pick from.
struct PlugIconPicker: View {
    @Environment(\.dismiss) private var dismiss
    let selected: String
    var choices: [(symbol: String, label: String)] = PlugIcon.choices
    let onPick: (String) -> Void

    private let columns = [GridItem(.adaptive(minimum: 72), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(choices, id: \.symbol) { choice in
                        Button {
                            onPick(choice.symbol)
                            dismiss()
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: choice.symbol)
                                    .font(.title)
                                    .frame(width: 60, height: 60)
                                    .background(
                                        choice.symbol == selected ? Color.accentColor.opacity(0.2) : Color(.secondarySystemBackground),
                                        in: RoundedRectangle(cornerRadius: 14))
                                    .overlay {
                                        if choice.symbol == selected {
                                            RoundedRectangle(cornerRadius: 14)
                                                .stroke(Color.accentColor, lineWidth: 2)
                                        }
                                    }
                                Text(choice.label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(choice.label)
                    }
                }
                .padding()
            }
            .navigationTitle("Choose icon")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
