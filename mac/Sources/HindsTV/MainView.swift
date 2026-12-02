import AppKit
import HindsCore
import SwiftUI

struct MainView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerController
    @State private var columns: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
        } content: {
            Group {
                switch model.section {
                case .live: ChannelList()
                case .vod: VideoGrid()
                case .radio: StationList()
                }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 380, max: 560)
        } detail: {
            if model.section == .vod, let video = model.selectedVideo, player.owner != .video {
                VideoDetails(video: video)
            } else {
                PlayerPane()
                    .onTapGesture(count: 2) { model.playerOnly.toggle() }
            }
        }
        .navigationTitle(model.section.rawValue)
        .onChange(of: model.playerOnly) { only in
            withAnimation { columns = only ? .detailOnly : .all }
        }
        .onChange(of: columns) { visibility in
            if visibility != .detailOnly && model.playerOnly { model.playerOnly = false }
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.section) {
                ForEach(AppSection.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)

            switch model.section {
            case .live:
                List(model.groupsForSidebar, selection: groupSelection) { group in
                    Label(group.title, systemImage: icon(for: group.id)).tag(group.id)
                }
            case .vod:
                List(model.vodCategories, selection: $model.selectedCategoryID) { category in
                    Text(category.title)
                }
            case .radio:
                List {
                    Label("All stations", systemImage: "radio")
                }
            }
            Divider()
            HStack {
                Text(model.accountLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if model.loadingChannels { ProgressView().controlSize(.small) }
            }
            .padding(10)
        }
    }

    private var groupSelection: Binding<String?> {
        Binding(get: { model.selectedGroupID }, set: { if let id = $0 { model.selectedGroupID = id } })
    }

    private func icon(for id: String) -> String {
        switch id {
        case AppModel.favoritesID: return "star.fill"
        case AppModel.allID: return "square.grid.2x2"
        default: return "folder"
        }
    }
}

struct ChannelList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let error = model.channelError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.hindsLive).font(.callout)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollViewReader { proxy in
                List(model.visibleChannels, selection: selection) { channel in
                    ChannelRow(channel: channel)
                        .tag(channel.id)
                        .contextMenu {
                            Button("Watch") { model.play(channel) }
                            Button(model.favorites.contains(channel.id) ? "Remove from Favourites" : "Add to Favourites") {
                                model.toggleFavorite(channel)
                            }
                        }
                }
                .onChange(of: model.currentChannel?.id) { id in
                    if let id { withAnimation { proxy.scrollTo(id) } }
                }
            }
            .overlay {
                if model.visibleChannels.isEmpty {
                    if model.loadingChannels && model.channels.isEmpty {
                        ProgressView("Loading channels…")
                    } else {
                        Text(emptyText).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                    }
                }
            }
        }
        .searchable(text: $model.channelSearch, placement: .toolbar, prompt: "Channels")
        .toolbar {
            ToolbarItem {
                Button { model.refreshChannels() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Refresh channels and guide")
                    .disabled(model.loadingChannels)
            }
        }
    }

    private var emptyText: String {
        if !model.channelSearch.isEmpty { return "No channels match \"\(model.channelSearch)\"." }
        if model.selectedGroupID == AppModel.favoritesID { return "No favourites yet. Right-click a channel, or press ⌘D while it plays." }
        return "No channels."
    }

    /// Selecting a row plays it.
    private var selection: Binding<String?> {
        Binding(get: { model.currentChannel?.id }, set: { id in
            if let id, id != model.currentChannel?.id, let channel = model.visibleChannels.first(where: { $0.id == id }) {
                model.play(channel)
            }
        })
    }
}

struct ChannelRow: View {
    @EnvironmentObject private var model: AppModel
    let channel: Channel

    var body: some View {
        let now = model.nowNext(channel).now
        HStack(spacing: 10) {
            Text(channel.number > 0 ? "\(channel.number)" : "")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(width: 38, alignment: .trailing)
            Artwork(url: channel.logo, size: 30, symbol: "tv")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(channel.name).lineLimit(1)
                    if model.favorites.contains(channel.id) { Image(systemName: "star.fill").font(.caption2).foregroundStyle(Color.hindsGold) }
                }
                if let now {
                    Text(now.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if model.currentChannel?.id == channel.id {
                Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.hindsGold)
            }
        }
        .padding(.vertical, 2)
        .id(channel.id)
    }
}

struct StationList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List(model.stations, selection: selection) { station in
            HStack(spacing: 10) {
                Artwork(url: station.logo, size: 30, symbol: "radio")
                Text(station.name).lineLimit(1)
                Spacer()
                if model.currentStation?.id == station.id { Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.hindsGold) }
            }
            .tag(station.id)
        }
        .overlay {
            if model.stations.isEmpty { Text("No radio stations.").foregroundStyle(.secondary) }
        }
    }

    private var selection: Binding<String?> {
        Binding(get: { model.currentStation?.id }, set: { id in
            if let id, let station = model.stations.first(where: { $0.id == id }) { model.playStation(station) }
        })
    }
}
