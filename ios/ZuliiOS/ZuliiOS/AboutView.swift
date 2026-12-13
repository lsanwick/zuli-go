import SwiftUI

/// About Zwitch: version, author, source code and protocol notes.
struct AboutView: View {
    @Environment(PlugHub.self) private var hub
    private static let repo = "https://github.com/lsanwick/zwitch"

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image("AboutIcon")
                        .resizable()
                        .frame(width: 88, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .accessibilityHidden(true)
                    Text("Zwitch")
                        .font(.title2.weight(.bold))
                    Text("Works with Zuli Smartplugs")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                LabeledContent("Version", value: version)
                LabeledContent("Author", value: "Luke Sanwick")
                link("Author on GitHub", "person.crop.circle", "https://github.com/lsanwick")
            }

            Section {
                Toggle(isOn: Binding(get: { hub.demoMode }, set: { hub.demoMode = $0 })) {
                    Label("Demo Mode", systemImage: "sparkles.rectangle.stack")
                }
            } footer: {
                Text("Adds a few made-up plugs and groups so you can try everything without a plug. They don't use Bluetooth, and turning this off removes them.")
            }

            Section {
                link("Source code", "chevron.left.forwardslash.chevron.right", Self.repo)
                link("Bluetooth protocol notes", "doc.text", Self.repo + "/blob/main/docs/BLE-Protocol.md")
                link("Report a problem", "exclamationmark.bubble", Self.repo + "/issues")
                link("zuli-go: Go library, CLI and server", "server.rack", "https://github.com/lsanwick/zuli-go")
            } header: {
                Text("Open source")
            } footer: {
                Text("Zwitch is open source. The plug protocol was worked out independently by watching how the plugs talk over Bluetooth.")
            }

            Section {
            } footer: {
                Text("Zwitch is an independent project and isn't affiliated with or endorsed by Zuli. Zuli and Zuli Smartplug are trademarks of their owners. Everything stays on your phone: no accounts, no tracking, no data sent anywhere.")
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func link(_ title: String, _ symbol: String, _ url: String) -> some View {
        Link(destination: URL(string: url)!) {
            HStack {
                Label(title, systemImage: symbol)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}
