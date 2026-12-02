import Foundation

/// Where channels, videos and radio come from: a MAC portal or an M3U playlist / single link.
public protocol MediaSource: AnyObject, Sendable {
    var userAgent: String { get }
    func loadChannels() async throws -> (groups: [ChannelGroup], channels: [Channel])
    func liveURL(_ channel: Channel) async throws -> URL
    /// Programmes by channel id, from about 2 hours ago to 12 hours ahead.
    func guide(_ channels: [Channel]) async throws -> [String: [Programme]]
    func videoCategories() async throws -> [ChannelGroup]
    func videos(category: String, page: Int, byName: Bool, search: String) async throws -> VideoPage
    func episodes(_ video: VideoItem) async throws -> [Episode]
    func videoURL(_ video: VideoItem, episode: Episode?) async throws -> URL
    func radio() async throws -> [RadioStation]
    func radioURLs(_ station: RadioStation) async throws -> [URL]
    func account() async throws -> AccountInfo?
    /// Keep-alive interval in seconds, if the source needs one while in use.
    func keepAliveInterval() async -> TimeInterval?
    func keepAlive() async
}

public extension VideoItem {
    /// Series stored as one item with an episode list (`series: [1,2,3]`): one entry per number.
    func numberedEpisodes() -> [Episode] {
        episodeNumbers.map { Episode(key: "\(id):\($0)", title: "Episode \($0)", season: nil, number: $0, stream: stream, series: $0) }
    }
}

func makeURL(_ s: String) throws -> URL {
    guard let u = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme != nil else {
        throw HindsError.stream("This stream's address isn't valid.")
    }
    return u
}

// MARK: - Stalker portal

public final class StalkerSource: MediaSource {
    public let client: StalkerClient

    public init(client: StalkerClient) { self.client = client }

    public var userAgent: String { client.profile.userAgent }

    public func loadChannels() async throws -> (groups: [ChannelGroup], channels: [Channel]) {
        let channels = try await client.channels()
        // Some panels don't implement get_genres; channels still show under All.
        var groups: [ChannelGroup] = []
        do {
            groups = try await client.genres()
        } catch let e as HindsError where e.isAuthFailed {
            throw e
        } catch {
            groups = []
        }
        let used = Set(channels.map(\.groupID))
        return (groups.filter { used.contains($0.id) }, channels)
    }

    public func liveURL(_ channel: Channel) async throws -> URL { try makeURL(try await client.streamURL(cmd: channel.stream)) }

    public func guide(_ channels: [Channel]) async throws -> [String: [Programme]] {
        let now = Int64(Date().timeIntervalSince1970)
        let known = Set(channels.map(\.id))
        return try await client.epg(periodHours: 12).filter { known.contains($0.key) }
            .mapValues { $0.filter { $0.stop > now - 7200 }.sorted { $0.start < $1.start } }
    }

    public func videoCategories() async throws -> [ChannelGroup] { try await client.videoCategories() }

    public func videos(category: String, page: Int, byName: Bool, search: String) async throws -> VideoPage {
        try await client.videoPage(categoryID: category, page: page, byName: byName, search: search)
    }

    public func episodes(_ video: VideoItem) async throws -> [Episode] {
        if !video.episodeNumbers.isEmpty { return video.numberedEpisodes() }
        return try await client.videoEpisodes(movieID: video.id)
    }

    public func videoURL(_ video: VideoItem, episode: Episode?) async throws -> URL {
        try makeURL(try await client.videoURL(cmd: episode?.stream ?? video.stream, series: episode?.series))
    }

    public func radio() async throws -> [RadioStation] {
        do {
            return try await client.radio()
        } catch let e as HindsError where e.isAuthFailed {
            throw e
        } catch {
            return [] // radio is an optional portal module
        }
    }

    public func radioURLs(_ station: RadioStation) async throws -> [URL] {
        try await client.radioURLs(cmd: station.stream).compactMap { URL(string: $0) }
    }

    public func account() async throws -> AccountInfo? { try await client.accountInfo() }

    public func keepAliveInterval() async -> TimeInterval? {
        TimeInterval(await client.stalkerSession?.timeslotSeconds ?? 90)
    }

    public func keepAlive() async { try? await client.watchdog() }
}

// MARK: - M3U playlist or a single stream link

public final class PlaylistSource: MediaSource, @unchecked Sendable {
    public static let defaultUserAgent = "HindsTV/0.1 (Macintosh)"
    public let playlistURL: String
    public let guideURL: String?
    public let userAgent = PlaylistSource.defaultUserAgent

    private let lock = NSLock()
    private var videoItems: [VideoItem] = []
    private var stations: [RadioStation] = []
    private var playlistGuideURL: String?
    private let session: URLSession

    public init(playlistURL: String, guideURL: String?, configuration: URLSessionConfiguration = .ephemeral) {
        self.playlistURL = playlistURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.guideURL = guideURL.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration)
    }

    private static let streamExtensions: Set<String> = ["ts", "mp4", "mkv", "m3u8", "mp3", "aac", "mpd"]

    public func loadChannels() async throws -> (groups: [ChannelGroup], channels: [Channel]) {
        let source = try makeURL(playlistURL)
        let ext = source.pathExtension.lowercased()
        if ext != "m3u" && ext != "m3u8" && Self.streamExtensions.contains(ext) { return single(source) }
        var request = URLRequest(url: source)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw HindsError.playlist("The playlist couldn't be loaded (HTTP \(http.statusCode)).")
        }
        // Sniff the start: a stream link (TS, or an HLS media playlist) is one channel, not a list.
        var data = Data()
        var sniffed = false
        for try await byte in bytes {
            data.append(byte)
            if !sniffed && data.count >= 512 {
                sniffed = true
                let head = String(decoding: data.prefix(512), as: UTF8.self)
                if !head.contains("#EXTINF") && !head.hasPrefix("#EXTM3U") && !head.contains("\n#EXTM3U") { return single(source) }
                if head.contains("#EXT-X-") && !head.contains("#EXTINF:-1") && !head.contains("tvg-") { return single(source) }
            }
            if data.count > 200 << 20 { throw HindsError.playlist("The playlist is too large.") }
        }
        let text = String(decoding: data, as: UTF8.self)
        if text.contains("#EXT-X-TARGETDURATION") || text.contains("#EXT-X-STREAM-INF") { return single(source) }
        let playlist = M3UParser.parse(text)
        if playlist.entries.isEmpty { throw HindsError.playlist("The playlist is empty.") }
        return build(playlist)
    }

    private func single(_ source: URL) -> (groups: [ChannelGroup], channels: [Channel]) {
        lock.lock()
        videoItems = []
        stations = []
        lock.unlock()
        let name = M3UParser.nameFromURL(source.absoluteString)
        return ([], [Channel(id: "single", name: name, number: 1, groupID: "", logo: nil, stream: source.absoluteString, epgID: nil)])
    }

    func build(_ playlist: M3UParser.Playlist) -> (groups: [ChannelGroup], channels: [Channel]) {
        var channels: [Channel] = []
        var videos: [VideoItem] = []
        var radio: [RadioStation] = []
        var groups: [ChannelGroup] = []
        var groupIDs = Set<String>()
        var usedIDs = Set<String>()
        func uniqueID(_ base: String) -> String {
            var id = base
            var n = 2
            while !usedIDs.insert(id).inserted { id = "\(base)#\(n)"; n += 1 }
            return id
        }
        for entry in playlist.entries {
            let logo = entry.attributes["tvg-logo"].flatMap { $0.isEmpty ? nil : $0 }
            switch M3UParser.kind(entry) {
            case .live:
                let group = entry.group ?? ""
                if !group.isEmpty && groupIDs.insert(group).inserted { groups.append(ChannelGroup(id: group, title: group)) }
                let number = Int(entry.attributes["tvg-chno"] ?? "") ?? (channels.count + 1)
                channels.append(Channel(id: uniqueID("\(group)|\(entry.name)"), name: entry.name, number: number, groupID: group,
                                        logo: logo, stream: entry.url, epgID: entry.attributes["tvg-id"]))
            case .video:
                videos.append(VideoItem(id: uniqueID("v|\(entry.url)"), categoryID: entry.group ?? "Videos", title: entry.name,
                                        description: nil, poster: logo, year: nil, durationMinutes: 0, genres: nil,
                                        stream: entry.url, episodeNumbers: [], isSeries: false))
            case .radio:
                radio.append(RadioStation(id: uniqueID("r|\(entry.url)"), name: entry.name, number: radio.count + 1,
                                          logo: logo, stream: entry.url))
            }
        }
        lock.lock()
        videoItems = videos
        stations = radio
        playlistGuideURL = playlist.epgURL
        lock.unlock()
        return (groups, channels)
    }

    public func liveURL(_ channel: Channel) async throws -> URL { try makeURL(channel.stream) }

    public func guide(_ channels: [Channel]) async throws -> [String: [Programme]] {
        lock.lock()
        let address = guideURL ?? playlistGuideURL
        lock.unlock()
        guard let address, let source = URL(string: address) else { return [:] }
        var request = URLRequest(url: source)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 120
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw HindsError.playlist("The guide couldn't be loaded (HTTP \(http.statusCode)).")
        }
        let now = Int64(Date().timeIntervalSince1970)
        let refs = channels.map { XMLTVParser.ChannelRef(channelID: $0.id, epgID: $0.epgID, name: $0.name) }
        return XMLTVParser(from: now - 7200, to: now + 12 * 3600).parse(data, channels: refs)
    }

    public func videoCategories() async throws -> [ChannelGroup] {
        lock.lock(); defer { lock.unlock() }
        var seen = Set<String>()
        return videoItems.compactMap { seen.insert($0.categoryID).inserted ? ChannelGroup(id: $0.categoryID, title: $0.categoryID) : nil }
    }

    public func videos(category: String, page: Int, byName: Bool, search: String) async throws -> VideoPage {
        lock.lock()
        var items = videoItems.filter { $0.categoryID == category || category == "*" }
        lock.unlock()
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { items = items.filter { $0.title.localizedCaseInsensitiveContains(q) } }
        if byName { items.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending } }
        let size = 60
        let start = (page - 1) * size
        guard start < items.count else { return VideoPage(items: [], hasMore: false) }
        return VideoPage(items: Array(items[start..<min(start + size, items.count)]), hasMore: start + size < items.count)
    }

    public func episodes(_ video: VideoItem) async throws -> [Episode] { video.numberedEpisodes() }

    public func videoURL(_ video: VideoItem, episode: Episode?) async throws -> URL { try makeURL(episode?.stream ?? video.stream) }

    public func radio() async throws -> [RadioStation] {
        lock.lock(); defer { lock.unlock() }
        return stations
    }

    public func radioURLs(_ station: RadioStation) async throws -> [URL] { try [makeURL(station.stream)] }

    public func account() async throws -> AccountInfo? { nil }

    public func keepAliveInterval() async -> TimeInterval? { nil }

    public func keepAlive() async {}
}
