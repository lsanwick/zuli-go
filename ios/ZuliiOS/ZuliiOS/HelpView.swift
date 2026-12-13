import SwiftUI

/// "How it works": what the plug list shows and how to use it, each point
/// with a small mock of the real row so it reads like a screenshot.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HelpItem(title: "Plugs connect on their own",
                             text: "Every plug in range connects as soon as the app opens and stays connected while it's open, so the switch reacts right away.") {
                        MockCard {
                            MockRow(icon: "lamp.table", name: "Living room lamp", status: "On · 80%", watts: "42.3 W",
                                    dot: .connected, rssi: -55, isOn: true)
                            Divider().padding(.leading, 52)
                            MockRow(icon: "lamp.desk", name: "Desk", status: "Connecting…", watts: nil,
                                    dot: .connecting, rssi: -75, isOn: false)
                        }
                    }

                    HelpItem(title: "Plugs you've seen stay listed",
                             text: "A plug that's unplugged, too far away, or connected to another client is greyed out with when it was last seen. It reconnects by itself when it's back.") {
                        MockCard {
                            MockRow(icon: "heater.vertical", name: "Garage heater", status: "Out of range · seen 2 days ago",
                                    watts: nil, dot: .offline, rssi: nil, isOn: false, outOfRange: true)
                        }
                    }

                    HelpItem(title: "Tap, flip, drag, swipe",
                             text: "Tap a plug for brightness, power, schedules and its name and icon. Flip the switch to turn it on or off. Long-press and drag to reorder. Swipe left on an out-of-range plug to forget it.") {
                        VStack(spacing: 14) {
                            MockCard {
                                MockRow(icon: "sparkles", name: "Porch lights", status: "On · 100%", watts: "6.4 W",
                                        dot: .connected, rssi: -82, isOn: true)
                            }
                            .scaleEffect(1.03)
                            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                            .overlay(alignment: .topTrailing) {
                                GestureBadge(symbol: "hand.point.up.left.fill", label: "Hold & drag")
                                    .offset(x: -6, y: -16)
                            }
                            .padding(.top, 10)
                            MockCard {
                                HStack(spacing: 0) {
                                    MockRow(icon: "heater.vertical", name: "Garage heater", status: "Out of range",
                                            watts: nil, dot: .offline, rssi: nil, isOn: false, outOfRange: true)
                                        .offset(x: -24)
                                    Text("Forget")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 84)
                                        .frame(maxHeight: .infinity)
                                        .background(.red)
                                }
                                .frame(height: 56)
                                .clipped()
                            }
                            .padding(.top, 6)
                        }
                    }

                    HelpItem(title: "Signal",
                             text: "The bars show how well the phone hears each plug. With one bar, commands may be slow or drop; move the phone closer.") {
                        MockCard {
                            HStack {
                                ForEach([(-50, "Excellent"), (-65, "Good"), (-75, "Fair"), (-88, "Weak")], id: \.0) { rssi, label in
                                    VStack(spacing: 6) {
                                        SignalBars(rssi: rssi, height: 18)
                                        Text(label).font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity)
                                }
                            }
                            .padding(.vertical, 12)
                        }
                    }

                    HelpItem(title: "Schedules live on the plug",
                             text: "Schedules run on the plug itself, even when your phone is away. The app keeps a copy and puts it (and the plug's clock) back if the plug loses power.") {
                        MockCard {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.2.circlepath")
                                    .font(.title2)
                                    .foregroundStyle(.tint)
                                    .frame(width: 32)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("7:00 PM – 11:30 PM")
                                    Text("On, then off · Every day")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }

                    NavigationLink {
                        AboutView()
                    } label: {
                        HStack {
                            Label("About Zwitch", systemImage: "info.circle")
                            Spacer()
                            Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("How it works")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct HelpItem<Illustration: View>: View {
    let title: String
    let text: String
    @ViewBuilder let illustration: Illustration

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            illustration
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Text(title).font(.headline)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A rounded white card like a list section.
private struct MockCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// A static copy of the plug list row.
private struct MockRow: View {
    enum Dot { case connected, connecting, offline }

    let icon: String
    let name: String
    let status: String
    let watts: String?
    let dot: Dot
    let rssi: Int?
    let isOn: Bool
    var outOfRange = false

    var body: some View {
        HStack(spacing: 12) {
            PlugIconView(symbol: icon, isOn: isOn)
                .font(.title2)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1)
                HStack(spacing: 4) {
                    switch dot {
                    case .connected: Circle().fill(.green).frame(width: 6, height: 6)
                    case .connecting: ProgressView().controlSize(.mini)
                    case .offline: Circle().fill(.secondary.opacity(0.5)).frame(width: 6, height: 6)
                    }
                    Text(status).lineLimit(1)
                    if let watts {
                        Text("·")
                        Text(watts)
                    }
                    Spacer(minLength: 4)
                    if !outOfRange {
                        SignalBars(rssi: rssi, height: 12)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Toggle("Power", isOn: .constant(isOn))
                .labelsHidden()
                .opacity(outOfRange ? 0 : 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .opacity(outOfRange ? 0.55 : 1)
    }
}

/// A finger-and-label callout for gestures.
private struct GestureBadge: View {
    let symbol: String
    let label: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(label)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.tint, in: Capsule())
    }
}

#Preview {
    HelpView()
}
