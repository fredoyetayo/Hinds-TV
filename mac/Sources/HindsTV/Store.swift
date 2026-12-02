import Foundation
import HindsCore

enum SavedSource: Codable, Equatable {
    case portal(PortalProfile)
    case playlist(url: String, guide: String?)
}

/// Everything the app keeps between launches: the account (on this Mac only), the portal session,
/// the last channel, favourites, resume positions, and a cache of the channel list so launch plays
/// at once without waiting for the portal.
@MainActor
final class Store {
    private let defaults = UserDefaults.standard
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    var source: SavedSource? {
        get { defaults.data(forKey: "source").flatMap { try? decoder.decode(SavedSource.self, from: $0) } }
        set {
            if let newValue, let data = try? encoder.encode(newValue) {
                defaults.set(data, forKey: "source")
            } else {
                defaults.removeObject(forKey: "source")
            }
        }
    }

    var endpoint: String? {
        get { defaults.string(forKey: "endpoint") }
        set { defaults.set(newValue, forKey: "endpoint") }
    }

    var token: String? {
        get { defaults.string(forKey: "token") }
        set { defaults.set(newValue, forKey: "token") }
    }

    var lastChannelID: String? {
        get { defaults.string(forKey: "lastChannel") }
        set { defaults.set(newValue, forKey: "lastChannel") }
    }

    var lastGroupID: String? {
        get { defaults.string(forKey: "lastGroup") }
        set { defaults.set(newValue, forKey: "lastGroup") }
    }

    var favorites: [String] {
        get { defaults.stringArray(forKey: "favorites") ?? [] }
        set { defaults.set(newValue, forKey: "favorites") }
    }

    var autoplay: Bool {
        get { defaults.object(forKey: "autoplay") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoplay") }
    }

    var channelsSyncedAt: Date? {
        get { defaults.object(forKey: "channelsSyncedAt") as? Date }
        set { defaults.set(newValue, forKey: "channelsSyncedAt") }
    }

    // MARK: Resume positions (seconds), keyed by video + episode

    func resumePosition(_ key: String) -> Double? { (defaults.dictionary(forKey: "resume") as? [String: Double])?[key] }

    func setResumePosition(_ key: String, _ seconds: Double?) {
        var all = defaults.dictionary(forKey: "resume") as? [String: Double] ?? [:]
        all[key] = seconds
        if all.count > 500 { all = Dictionary(uniqueKeysWithValues: all.sorted { $0.key < $1.key }.suffix(400).map { ($0.key, $0.value) }) }
        defaults.set(all, forKey: "resume")
    }

    // MARK: Channel cache

    private struct ChannelCache: Codable {
        let groups: [ChannelGroup]
        let channels: [Channel]
    }

    private var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hinds TV", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("channels.json")
    }

    func loadChannels() -> (groups: [ChannelGroup], channels: [Channel])? {
        guard let data = try? Data(contentsOf: cacheURL), let cache = try? decoder.decode(ChannelCache.self, from: data) else { return nil }
        return (cache.groups, cache.channels)
    }

    func saveChannels(groups: [ChannelGroup], channels: [Channel]) {
        if let data = try? encoder.encode(ChannelCache(groups: groups, channels: channels)) {
            try? data.write(to: cacheURL, options: .atomic)
        }
        channelsSyncedAt = Date()
    }

    /// Change account: forget the account and everything tied to it.
    func clearAccount() {
        for key in ["source", "endpoint", "token", "lastChannel", "lastGroup", "channelsSyncedAt"] { defaults.removeObject(forKey: key) }
        try? FileManager.default.removeItem(at: cacheURL)
    }
}
