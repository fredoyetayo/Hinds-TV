import Foundation

/// Everything needed to log in to a Stalker/Ministra ("MAC") portal. Device identity fields are
/// user supplied and default to blank; most portals only check the MAC. We never guess identities.
public struct PortalProfile: Codable, Hashable, Sendable {
    public var portalURL: String
    public var mac: String
    public var stbType: String = PortalProfile.defaultSTBType
    public var serialNumber: String = ""
    public var deviceID: String = ""
    public var deviceID2: String = ""
    public var signature: String = ""
    public var timezone: String = PortalProfile.defaultTimezone
    public var userAgent: String = PortalProfile.defaultUserAgent

    public init(portalURL: String, mac: String) {
        self.portalURL = portalURL
        self.mac = mac
    }

    public static let defaultSTBType = "MAG250"
    public static let defaultTimezone = "Europe/London"
    public static let defaultUserAgent =
        "Mozilla/5.0 (QtEmbedded; U; Linux; C) AppleWebKit/533.3 (KHTML, like Gecko) MAG200 stbapp ver: 2 rev: 250 Safari/533.3"
    public static let defaultMACPrefix = "00:1A:79:"
    public static let stbTypes = ["MAG250", "MAG254", "MAG256", "MAG270", "MAG322", "MAG324", "MAG424", "AuraHD"]
}

public enum MAC {
    /// A fresh random MAG-style address for the user to register with their own provider, as STB
    /// Emu offers. Never used to probe portals.
    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        let tail = (0..<3).map { _ in String(format: "%02X", UInt8.random(in: 0...255, using: &rng)) }
        return PortalProfile.defaultMACPrefix + tail.joined(separator: ":")
    }

    /// `AA:BB:CC:DD:EE:FF`, or nil if `input` is not 12 hex digits.
    public static func normalize(_ input: String) -> String? {
        let hex = input.uppercased().filter { $0.isLetter || $0.isNumber }
        guard hex.count == 12, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        var parts: [String] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            parts.append(String(hex[i..<j]))
            i = j
        }
        return parts.joined(separator: ":")
    }

    /// `00:1A:79:••:••:77`: enough to recognise, not enough to copy.
    public static func mask(_ mac: String) -> String {
        let parts = mac.split(separator: ":").map(String.init)
        guard parts.count == 6 else { return "••:••:••:••:••:••" }
        return (parts[0..<3] + ["••", "••"] + [parts[5]]).joined(separator: ":")
    }
}

public struct StalkerSession: Sendable, Hashable {
    public let endpoint: String
    public let timeslotSeconds: Int
    public let watchdogTimeoutSeconds: Int
}

// MARK: - Source-neutral models (what the app shows)

public struct ChannelGroup: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

public struct Channel: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let number: Int
    public let groupID: String
    public let logo: String?
    /// Stalker `cmd`, or the playlist URL.
    public let stream: String
    public let epgID: String?

    public init(id: String, name: String, number: Int, groupID: String, logo: String?, stream: String, epgID: String?) {
        self.id = id; self.name = name; self.number = number; self.groupID = groupID
        self.logo = logo; self.stream = stream; self.epgID = epgID
    }
}

/// One guide entry; times are epoch seconds.
public struct Programme: Codable, Hashable, Sendable {
    public let start: Int64
    public let stop: Int64
    public let title: String
    public let description: String?

    public init(start: Int64, stop: Int64, title: String, description: String?) {
        self.start = start; self.stop = stop; self.title = title; self.description = description
    }

    public func isOn(at now: Int64) -> Bool { start <= now && now < stop }
}

public struct VideoItem: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let categoryID: String
    public let title: String
    public let description: String?
    public let poster: String?
    public let year: String?
    public let durationMinutes: Int
    public let genres: String?
    public let stream: String
    public let episodeNumbers: [Int]
    public let isSeries: Bool

    public init(id: String, categoryID: String, title: String, description: String?, poster: String?, year: String?,
                durationMinutes: Int, genres: String?, stream: String, episodeNumbers: [Int], isSeries: Bool) {
        self.id = id; self.categoryID = categoryID; self.title = title; self.description = description
        self.poster = poster; self.year = year; self.durationMinutes = durationMinutes; self.genres = genres
        self.stream = stream; self.episodeNumbers = episodeNumbers; self.isSeries = isSeries
    }

    public var hasEpisodes: Bool { isSeries || !episodeNumbers.isEmpty }
}

public struct VideoPage: Sendable {
    public let items: [VideoItem]
    public let hasMore: Bool
    public init(items: [VideoItem], hasMore: Bool) { self.items = items; self.hasMore = hasMore }
}

public struct Episode: Codable, Hashable, Identifiable, Sendable {
    public let key: String
    public let title: String
    public let season: String?
    public let number: Int
    public let stream: String
    /// The episode number to send with `create_link` for series stored as one VOD item.
    public let series: Int?
    public var id: String { key }

    public init(key: String, title: String, season: String?, number: Int, stream: String, series: Int?) {
        self.key = key; self.title = title; self.season = season; self.number = number
        self.stream = stream; self.series = series
    }
}

public struct RadioStation: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let number: Int
    public let logo: String?
    public let stream: String

    public init(id: String, name: String, number: Int, logo: String?, stream: String) {
        self.id = id; self.name = name; self.number = number; self.logo = logo; self.stream = stream
    }
}

public struct AccountInfo: Sendable, Hashable {
    public let expiry: String?
    public let plan: String?
    public init(expiry: String?, plan: String?) { self.expiry = expiry; self.plan = plan }
}
