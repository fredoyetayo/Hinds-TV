import AppKit
import Foundation
import HindsCore

enum AppSection: String, CaseIterable, Identifiable {
    case live = "Live TV"
    case vod = "VOD"
    case radio = "Radio"
    var id: String { rawValue }
}

/// Navigation, live TV, VOD and radio for the whole app. Runs on the main actor; the portal client
/// does its own networking off it.
@MainActor
final class AppModel: ObservableObject {
    static let allID = "__all"
    static let favoritesID = "__fav"

    let store = Store()
    let player = PlayerController()

    @Published private(set) var source: SavedSource?
    @Published var section: AppSection = .live {
        didSet { if section != oldValue { sectionChanged() } }
    }
    @Published var playerOnly = false
    @Published var toast: String?

    // Live TV
    @Published private(set) var groups: [ChannelGroup] = []
    @Published private(set) var channels: [Channel] = [] { didSet { refreshVisible() } }
    @Published var selectedGroupID: String = AppModel.allID {
        didSet { store.lastGroupID = selectedGroupID; refreshVisible() }
    }
    @Published var channelSearch = "" { didSet { refreshVisible() } }
    @Published private(set) var visibleChannels: [Channel] = []
    @Published private(set) var currentChannel: Channel?
    @Published private(set) var favorites: Set<String> = [] { didSet { refreshVisible() } }
    @Published private(set) var guide: [String: [Programme]] = [:]
    @Published private(set) var loadingChannels = false
    @Published private(set) var channelError: String?
    @Published private(set) var now = Date()

    // VOD
    @Published private(set) var vodCategories: [ChannelGroup] = []
    @Published var selectedCategoryID: String? { didSet { if selectedCategoryID != oldValue { reloadVideos() } } }
    @Published private(set) var videos: [VideoItem] = []
    @Published private(set) var videosHaveMore = false
    @Published private(set) var loadingVideos = false
    @Published private(set) var videoError: String?
    @Published var videoSearch = ""
    @Published var videoSortByName = false { didSet { if videoSortByName != oldValue { reloadVideos() } } }
    @Published var selectedVideo: VideoItem? { didSet { if selectedVideo != oldValue { loadEpisodes() } } }
    @Published private(set) var episodes: [Episode] = []
    @Published private(set) var loadingEpisodes = false
    @Published private(set) var playingVideoKey: String?

    // Radio
    @Published private(set) var stations: [RadioStation] = []
    @Published private(set) var currentStation: RadioStation?

    // Account
    @Published private(set) var account: AccountInfo?

    private var mediaSource: MediaSource?
    private var previousChannelID: String?
    private var lastZapAt = Date.distantPast
    private var zapTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var guideLoadedAt: Date?
    private var videoPage = 0
    private var videoTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    init() {
        favorites = Set(store.favorites)
        source = store.source
        player.onProgress = { [weak self] position, duration in self?.saveProgress(position, duration) }
        if source != nil { start(playLast: store.autoplay) }
        installKeys()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                self.now = Date()
                if let loaded = self.guideLoadedAt, Date().timeIntervalSince(loaded) > 4 * 3600 { self.loadGuide() }
            }
        }
    }

    // MARK: - Account

    var accountLabel: String {
        switch source {
        case let .portal(p): return "\(Self.host(p.portalURL)) · \(MAC.mask(p.mac))"
        case let .playlist(url, _): return Self.host(url)
        case nil: return ""
        }
    }

    static func host(_ s: String) -> String {
        let withScheme = s.contains("://") ? s : "http://\(s)"
        return URL(string: withScheme)?.host ?? s
    }

    /// Checks the account works, then keeps it (only on this Mac) and opens Live TV.
    func connect(_ newSource: SavedSource) async throws {
        player.stop()
        let source = makeSource(newSource, endpoint: nil, token: nil)
        let loaded = try await source.loadChannels()
        store.clearAccount()
        store.source = newSource
        self.source = newSource
        mediaSource = source
        apply(loaded)
        await saveSession()
        selectedGroupID = Self.allID
        section = .live
        afterConnect()
        if let first = loaded.channels.first { play(first) }
    }

    func signOut() {
        player.stop()
        keepAliveTask?.cancel()
        store.clearAccount()
        source = nil
        mediaSource = nil
        groups = []
        channels = []
        currentChannel = nil
        guide = [:]
        vodCategories = []
        videos = []
        stations = []
        account = nil
    }

    private func makeSource(_ saved: SavedSource, endpoint: String?, token: String?) -> MediaSource {
        switch saved {
        case let .portal(profile):
            return StalkerSource(client: StalkerClient(profile: profile, knownEndpoint: endpoint, knownToken: token))
        case let .playlist(url, guide):
            return PlaylistSource(playlistURL: url, guideURL: guide)
        }
    }

    /// Launch: channels from the cache and the last channel straight away; the portal refreshes behind.
    private func start(playLast: Bool) {
        guard let saved = source else { return }
        mediaSource = makeSource(saved, endpoint: store.endpoint, token: store.token)
        if let cached = store.loadChannels() { apply(cached) }
        if let last = store.lastGroupID { selectedGroupID = last }
        if playLast, let id = store.lastChannelID, let channel = channels.first(where: { $0.id == id }) { play(channel) }
        let stale = store.channelsSyncedAt.map { Date().timeIntervalSince($0) > 12 * 3600 } ?? true
        if channels.isEmpty || stale || isPlaylist { refreshChannels() }
        afterConnect()
    }

    private var isPlaylist: Bool { if case .playlist = source { return true } else { return false } }

    private func afterConnect() {
        loadGuide()
        loadAccount()
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let source = self?.mediaSource, let interval = await source.keepAliveInterval() else { return }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                await source.keepAlive()
            }
        }
    }

    private func apply(_ loaded: (groups: [ChannelGroup], channels: [Channel])) {
        groups = loaded.groups
        channels = loaded.channels
        if selectedGroupID != Self.allID && selectedGroupID != Self.favoritesID && !groups.contains(where: { $0.id == selectedGroupID }) {
            selectedGroupID = Self.allID
        }
        if let current = currentChannel, let fresh = channels.first(where: { $0.id == current.id }) { currentChannel = fresh }
    }

    private func saveSession() async {
        guard let stalker = mediaSource as? StalkerSource else { return }
        store.endpoint = await stalker.client.currentEndpoint
        store.token = await stalker.client.currentToken
    }

    func refreshChannels() {
        guard let source = mediaSource, !loadingChannels else { return }
        loadingChannels = true
        channelError = nil
        Task {
            defer { loadingChannels = false }
            do {
                let loaded = try await source.loadChannels()
                apply(loaded)
                store.saveChannels(groups: loaded.groups, channels: loaded.channels)
                await saveSession()
                if currentChannel == nil, player.owner == nil, section == .live, store.autoplay,
                   let id = store.lastChannelID, let channel = channels.first(where: { $0.id == id }) {
                    play(channel)
                }
                loadGuide()
            } catch {
                channelError = ErrorText.describe(error)
            }
        }
    }

    private func loadAccount() {
        guard let source = mediaSource else { return }
        Task { account = try? await source.account() }
    }

    // MARK: - Live TV

    var groupsForSidebar: [ChannelGroup] {
        [ChannelGroup(id: Self.favoritesID, title: "Favourites"), ChannelGroup(id: Self.allID, title: "All channels")] + groups
    }

    private func refreshVisible() {
        var list: [Channel]
        switch selectedGroupID {
        case Self.allID: list = channels
        case Self.favoritesID: list = channels.filter { favorites.contains($0.id) }
        default: list = channels.filter { $0.groupID == selectedGroupID }
        }
        let q = channelSearch.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            list = (selectedGroupID == Self.favoritesID ? list : channels).filter {
                $0.name.localizedCaseInsensitiveContains(q) || String($0.number) == q
            }
        }
        visibleChannels = list
    }

    func play(_ channel: Channel) {
        guard let source = mediaSource else { return }
        if let current = currentChannel, current.id != channel.id { previousChannelID = current.id }
        currentChannel = channel
        currentStation = nil
        store.lastChannelID = channel.id
        player.play(owner: .live, title: channel.name, userAgent: source.userAgent) { [weak self] in
            let url = try await source.liveURL(channel)
            await self?.saveSession()
            return [url]
        }
    }

    /// ▲/▼ within the current list. A lone press tunes at once; a burst settles for 500 ms, so
    /// portals don't rate-limit and the account's one stream isn't opened for every channel passed.
    func zap(_ delta: Int) {
        let list = visibleChannels.isEmpty ? channels : visibleChannels
        guard !list.isEmpty else { return }
        let index = currentChannel.flatMap { c in list.firstIndex { $0.id == c.id } } ?? -1
        let next = list[((index + delta) % list.count + list.count) % list.count]
        let burst = Date().timeIntervalSince(lastZapAt) < 0.6
        lastZapAt = Date()
        zapTask?.cancel()
        if !burst {
            play(next)
            return
        }
        player.stop()
        if let current = currentChannel { previousChannelID = previousChannelID ?? current.id }
        currentChannel = next
        zapTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, self.currentChannel?.id == next.id else { return }
            self.play(next)
        }
    }

    func previousChannel() {
        guard let id = previousChannelID, let channel = channels.first(where: { $0.id == id }) else { return }
        play(channel)
    }

    func toggleFavorite(_ channel: Channel? = nil) {
        guard let channel = channel ?? currentChannel else { return }
        if favorites.contains(channel.id) {
            favorites.remove(channel.id)
            show("Removed \(channel.name) from Favourites")
        } else {
            favorites.insert(channel.id)
            show("Added \(channel.name) to Favourites")
        }
        store.favorites = Array(favorites)
    }

    func nowNext(_ channel: Channel) -> (now: Programme?, next: Programme?) {
        guard let list = guide[channel.id], !list.isEmpty else { return (nil, nil) }
        let t = Int64(now.timeIntervalSince1970)
        guard let i = list.firstIndex(where: { $0.stop > t }) else { return (nil, nil) }
        let current = list[i].isOn(at: t) ? list[i] : nil
        let next = current == nil ? list[i] : (i + 1 < list.count ? list[i + 1] : nil)
        return (current, next)
    }

    func loadGuide() {
        guard let source = mediaSource, !channels.isEmpty else { return }
        let list = channels
        guideLoadedAt = Date()
        Task {
            do {
                let programmes = try await source.guide(list)
                if !programmes.isEmpty { guide = programmes }
            } catch {
                Diagnostics.shared.add("guide", "failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Sections

    private func sectionChanged() {
        // Leaving a section stops its playback: one stream per account.
        player.stop()
        playingVideoKey = nil
        currentStation = nil
        zapTask?.cancel()
        switch section {
        case .live:
            if let id = store.lastChannelID, let channel = channels.first(where: { $0.id == id }) { play(channel) }
        case .vod:
            if vodCategories.isEmpty { loadCategories() }
        case .radio:
            if stations.isEmpty { loadStations() }
        }
    }

    // MARK: - VOD

    private func loadCategories() {
        guard let source = mediaSource else { return }
        videoError = nil
        Task {
            do {
                vodCategories = try await source.videoCategories()
                if selectedCategoryID == nil { selectedCategoryID = vodCategories.first?.id }
                if vodCategories.isEmpty { videoError = "Your provider has no videos." }
            } catch {
                videoError = ErrorText.describe(error)
            }
        }
    }

    func reloadVideos() {
        videoTask?.cancel()
        videos = []
        videoPage = 0
        videosHaveMore = false
        loadMoreVideos()
    }

    func searchVideosSoon() {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.reloadVideos()
        }
    }

    func loadMoreVideos() {
        guard let source = mediaSource, let category = selectedCategoryID, !loadingVideos || videoPage == 0 else { return }
        let page = videoPage + 1
        loadingVideos = true
        videoError = nil
        let search = videoSearch, byName = videoSortByName
        videoTask = Task {
            do {
                let result = try await source.videos(category: category, page: page, byName: byName, search: search)
                guard !Task.isCancelled else { return }
                var seen = Set(videos.map(\.id))
                videos += result.items.filter { seen.insert($0.id).inserted }
                videoPage = page
                videosHaveMore = result.hasMore
                if videos.isEmpty { videoError = search.isEmpty ? "Nothing in this category." : "No videos match \"\(search)\"." }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { videoError = ErrorText.describe(error) }
            }
            if !Task.isCancelled { loadingVideos = false }
        }
    }

    private func loadEpisodes() {
        episodes = []
        guard let video = selectedVideo, video.hasEpisodes, let source = mediaSource else { return }
        loadingEpisodes = true
        Task {
            let list = (try? await source.episodes(video)) ?? []
            if selectedVideo?.id == video.id { episodes = list }
            loadingEpisodes = false
        }
    }

    static func resumeKey(_ video: VideoItem, _ episode: Episode?) -> String { "\(video.id)|\(episode?.key ?? "")" }

    func resumePosition(_ video: VideoItem, _ episode: Episode? = nil) -> Double? {
        store.resumePosition(Self.resumeKey(video, episode))
    }

    func playVideo(_ video: VideoItem, episode: Episode? = nil, fromStart: Bool = false) {
        guard let source = mediaSource else { return }
        let key = Self.resumeKey(video, episode)
        let start = fromStart ? nil : store.resumePosition(key)
        playingVideoKey = key
        currentChannel = nil
        let title = episode.map { "\(video.title) · \($0.title)" } ?? video.title
        player.play(owner: .video, title: title, userAgent: source.userAgent, startAt: start) {
            let url = try await source.videoURL(video, episode: episode)
            return [url]
        }
    }

    /// Netflix-style: keep the place after 30 s; forget it near the end.
    private func saveProgress(_ position: Double, _ duration: Double) {
        guard let key = playingVideoKey else { return }
        if position < 30 { return }
        store.setResumePosition(key, position > duration - max(60, duration * 0.05) ? nil : position)
    }

    // MARK: - Radio

    private func loadStations() {
        guard let source = mediaSource else { return }
        Task { stations = (try? await source.radio()) ?? [] }
    }

    func playStation(_ station: RadioStation) {
        guard let source = mediaSource else { return }
        currentStation = station
        currentChannel = nil
        player.play(owner: .radio, title: station.name, userAgent: source.userAgent) {
            try await source.radioURLs(station)
        }
    }

    // MARK: - Keys

    private var keyMonitor: Any?

    /// With the lists hidden (player only), the arrow keys work like the TV remote: up/down change
    /// channel (or skip 30 s in a video), left is the previous channel (or back 10 s), space pauses,
    /// Return or Escape shows the lists again.
    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.playerOnly,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return event }
            if NSApp.keyWindow?.firstResponder is NSText { return event }
            let live = self.section == .live
            switch event.keyCode {
            case 126: if live { self.zap(-1) } else { self.player.seek(by: 30) }
            case 125: if live { self.zap(1) } else { self.player.seek(by: -30) }
            case 123: if live { self.previousChannel() } else { self.player.seek(by: -10) }
            case 124: if live { return event } else { self.player.seek(by: 10) }
            case 36, 53: self.playerOnly = false
            case 49: self.player.togglePause()
            default: return event
            }
            return nil
        }
    }

    // MARK: - Messages

    func show(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled { self?.toast = nil }
        }
    }
}
