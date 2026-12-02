import HindsCore
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.source == nil {
            SetupView()
        } else {
            MainView()
        }
    }
}

/// MAC portal (URL + MAC, which can be generated for the user to register with their provider)
/// or an M3U playlist / single stream link with an optional XMLTV guide.
struct SetupView: View {
    enum Kind: String, CaseIterable, Identifiable {
        case portal = "MAC portal"
        case playlist = "Playlist or link"
        var id: String { rawValue }
    }

    @EnvironmentObject private var model: AppModel
    var onCancel: (() -> Void)?

    @State private var kind: Kind = .portal
    @State private var portalURL = ""
    @State private var mac = ""
    @State private var stbType = PortalProfile.defaultSTBType
    @State private var playlistURL = ""
    @State private var guideURL = ""
    @State private var connecting = false
    @State private var error: String?
    @State private var generated = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Image(systemName: "play.tv.fill").font(.system(size: 34)).foregroundStyle(Color.hindsGold)
                VStack(alignment: .leading) {
                    Text("Hinds TV").font(.largeTitle.bold())
                    Text("Sign in with your IPTV provider.").foregroundStyle(.secondary)
                }
            }
            Picker("", selection: $kind) {
                ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Form {
                switch kind {
                case .portal:
                    TextField("Portal URL", text: $portalURL, prompt: Text("http://example.com/c/"))
                    HStack {
                        TextField("MAC address", text: $mac, prompt: Text("00:1A:79:00:00:00"))
                        Button("Generate") {
                            mac = MAC.generate()
                            generated = true
                        }
                    }
                    if generated {
                        Text("Register this MAC address with your provider before you connect.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Picker("STB model", selection: $stbType) {
                        ForEach(PortalProfile.stbTypes, id: \.self) { Text($0).tag($0) }
                    }
                case .playlist:
                    TextField("Playlist or stream URL", text: $playlistURL, prompt: Text("http://example.com/playlist.m3u"))
                    TextField("TV guide (XMLTV) URL, optional", text: $guideURL, prompt: Text("Leave empty to use the playlist's own"))
                }
            }
            .formStyle(.grouped)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.hindsLive)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Your account details stay on this Mac.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                if let onCancel { Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction) }
                Button {
                    Task { await connect() }
                } label: {
                    if connecting { ProgressView().controlSize(.small) } else { Text("Connect") }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(connecting)
            }
        }
        .padding(32)
        .frame(maxWidth: 620)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func connect() async {
        error = nil
        let source: SavedSource
        switch kind {
        case .portal:
            let url = portalURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { error = "Enter the portal URL your provider gave you."; return }
            guard let normalized = MAC.normalize(mac) else { error = "A MAC address is 12 letters and digits, like 00:1A:79:12:34:56."; return }
            var profile = PortalProfile(portalURL: url, mac: normalized)
            profile.stbType = stbType
            source = .portal(profile)
        case .playlist:
            let url = playlistURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { error = "Enter your playlist or stream URL."; return }
            let guide = guideURL.trimmingCharacters(in: .whitespacesAndNewlines)
            source = .playlist(url: url, guide: guide.isEmpty ? nil : guide)
        }
        connecting = true
        defer { connecting = false }
        do {
            try await model.connect(source)
            onCancel?()
        } catch {
            self.error = ErrorText.describe(error)
        }
    }
}
