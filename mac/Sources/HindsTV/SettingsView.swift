import HindsCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            AccountSettings().tabItem { Label("Account", systemImage: "person.crop.circle") }
            DiagnosticsSettings().tabItem { Label("Diagnostics", systemImage: "stethoscope") }
        }
        .frame(width: 600, height: 500)
    }
}

struct AccountSettings: View {
    @EnvironmentObject private var model: AppModel
    @State private var changing = false
    @AppStorage("autoplay") private var autoplay = true

    var body: some View {
        if changing {
            SetupView(onCancel: { changing = false })
        } else {
            Form {
                SwiftUI.Section("Account") {
                    switch model.source {
                    case let .portal(profile)?:
                        LabeledContent("Type", value: "MAC portal")
                        LabeledContent("Portal", value: AppModel.host(profile.portalURL))
                        LabeledContent("MAC address", value: MAC.mask(profile.mac))
                        LabeledContent("Expires", value: model.account?.expiry ?? "—")
                        if let plan = model.account?.plan { LabeledContent("Plan", value: plan) }
                    case let .playlist(url, guide)?:
                        LabeledContent("Type", value: "Playlist")
                        LabeledContent("Playlist", value: AppModel.host(url))
                        LabeledContent("Guide", value: guide.map(AppModel.host) ?? "From the playlist")
                    case nil:
                        Text("Not signed in.")
                    }
                    HStack {
                        Button("Change account…") { changing = true }
                        if model.source != nil {
                            Button("Sign out", role: .destructive) { model.signOut() }
                        }
                    }
                }
                SwiftUI.Section("Playback") {
                    Toggle("Play the last channel when Hinds TV opens", isOn: $autoplay)
                }
                SwiftUI.Section("About") {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")
                }
            }
            .formStyle(.grouped)
        }
    }
}

struct DiagnosticsSettings: View {
    @State private var entries = Diagnostics.shared.recent()
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading) {
            Text("What the portal and the player said recently. Addresses, tokens and MACs are hidden.")
                .font(.callout).foregroundStyle(.secondary)
            List(entries) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(formatter.string(from: entry.at))  \(entry.area)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(entry.message).font(.callout.monospaced()).textSelection(.enabled)
                }
            }
            HStack {
                Button("Refresh") { entries = Diagnostics.shared.recent() }
                Button("Clear") {
                    Diagnostics.shared.clear()
                    entries = []
                }
            }
        }
        .padding()
        .onAppear { entries = Diagnostics.shared.recent() }
    }
}
