import Foundation

/// Streams an XMLTV guide through Foundation's SAX parser, keeping only programmes for our
/// channels inside the time window. Channels match by XMLTV id against the playlist's `tvg-id`,
/// falling back to the guide's display names against our channel names (case-insensitive).
public final class XMLTVParser: NSObject, XMLParserDelegate {
    public struct ChannelRef: Sendable {
        public let channelID: String
        public let epgID: String?
        public let name: String
        public init(channelID: String, epgID: String?, name: String) {
            self.channelID = channelID; self.epgID = epgID; self.name = name
        }
    }

    private let from: Int64
    private let to: Int64
    private var byEPGID: [String: [String]] = [:]
    private var byName: [String: [String]] = [:]
    private var resolved: [String: [String]] = [:]
    private var result: [String: [Programme]] = [:]

    // Parser state
    private var currentChannelID: String?
    private var displayNames: [String] = []
    private var programme: (channels: [String], start: Int64, stop: Int64)?
    private var title: String?
    private var desc: String?
    private var text = ""
    private var collecting = false

    public init(from: Int64, to: Int64) {
        self.from = from
        self.to = to
    }

    /// Guide data (plain or gzip) → programmes by our channel id, sorted by start.
    public func parse(_ data: Data, channels: [ChannelRef]) -> [String: [Programme]] {
        for c in channels {
            if let e = c.epgID?.trimmingCharacters(in: .whitespaces), !e.isEmpty { byEPGID[e.lowercased(), default: []].append(c.channelID) }
            byName[c.name.lowercased(), default: []].append(c.channelID)
        }
        let xml = Gzip.isGzip(data) ? (Gzip.decompress(data) ?? Data()) : data
        let parser = XMLParser(data: xml)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return result.mapValues { $0.sorted { $0.start < $1.start } }
    }

    public func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                       qualifiedName: String?, attributes: [String: String] = [:]) {
        switch name {
        case "channel":
            currentChannelID = attributes["id"]
            displayNames = []
        case "display-name" where currentChannelID != nil, "title" where programme != nil, "desc" where programme != nil:
            text = ""
            collecting = true
        case "programme":
            guard let channel = attributes["channel"],
                  let start = Self.parseTime(attributes["start"]), let stop = Self.parseTime(attributes["stop"]),
                  stop > from, start < to,
                  let ours = resolved[channel] ?? byEPGID[channel.lowercased()] else { programme = nil; return }
            programme = (ours, start, stop)
            title = nil
            desc = nil
        default: break
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        if collecting { text += string }
    }

    public func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch name {
        case "display-name" where collecting:
            displayNames.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
            collecting = false
        case "title" where collecting:
            if title == nil { title = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            collecting = false
        case "desc" where collecting:
            if desc == nil { desc = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            collecting = false
        case "channel":
            if let id = currentChannelID {
                let ours = byEPGID[id.lowercased()] ?? displayNames.lazy.compactMap { self.byName[$0.lowercased()] }.first
                if let ours { resolved[id] = ours }
            }
            currentChannelID = nil
        case "programme":
            if let p = programme, let t = title, !t.isEmpty {
                let entry = Programme(start: p.start, stop: p.stop, title: t, description: desc?.isEmpty == false ? desc : nil)
                for id in p.channels { result[id, default: []].append(entry) }
            }
            programme = nil
        default: break
        }
    }

    /// `20240101120000 +0100` (offset optional, UTC when missing) → epoch seconds.
    public static func parseTime(_ value: String?) -> Int64? {
        guard let value else { return nil }
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: " ")
        guard let stamp = parts.first, stamp.count >= 14 else { return nil }
        let digits = Array(stamp.prefix(14))
        guard digits.allSatisfy(\.isNumber) else { return nil }
        func num(_ a: Int, _ b: Int) -> Int { Int(String(digits[a..<b])) ?? 0 }
        var c = DateComponents()
        c.year = num(0, 4); c.month = num(4, 6); c.day = num(6, 8)
        c.hour = num(8, 10); c.minute = num(10, 12); c.second = num(12, 14)
        var offset = 0
        if parts.count > 1 {
            let o = Array(parts[1])
            if o.count == 5, o[0] == "+" || o[0] == "-", let h = Int(String(o[1..<3])), let m = Int(String(o[3..<5])) {
                offset = (h * 3600 + m * 60) * (o[0] == "-" ? -1 : 1)
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let date = calendar.date(from: c) else { return nil }
        return Int64(date.timeIntervalSince1970) - Int64(offset)
    }
}

public enum Gzip {
    public static func isGzip(_ data: Data) -> Bool {
        data.count > 18 && data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
    }

    /// Foundation inflates raw DEFLATE; gzip is that plus a header (RFC 1952) and an 8-byte trailer.
    public static func decompress(_ data: Data) -> Data? {
        let b = [UInt8](data)
        guard b.count > 18, b[0] == 0x1F, b[1] == 0x8B, b[2] == 8 else { return nil }
        let flags = b[3]
        var i = 10
        if flags & 0x04 != 0 { // FEXTRA
            guard i + 2 <= b.count else { return nil }
            i += 2 + (Int(b[i]) | (Int(b[i + 1]) << 8))
        }
        if flags & 0x08 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 } // FNAME
        if flags & 0x10 != 0 { while i < b.count && b[i] != 0 { i += 1 }; i += 1 } // FCOMMENT
        if flags & 0x02 != 0 { i += 2 } // FHCRC
        guard i < b.count - 8 else { return nil }
        let deflated = Data(b[i..<(b.count - 8)])
        return try? (deflated as NSData).decompressed(using: .zlib) as Data
    }
}
