import Foundation

/// Parses extended M3U playlists line by line: `#EXTM3U url-tvg="…"`,
/// `#EXTINF:-1 tvg-id="…" tvg-logo="…" group-title="…",Name`, `#EXTGRP:`, then the stream URL.
/// Bare URL lines without `#EXTINF` are accepted too.
public enum M3UParser {
    public struct Entry: Hashable, Sendable {
        public let name: String
        public let url: String
        public let attributes: [String: String]
        public let group: String?
    }

    public struct Playlist: Sendable {
        public let header: [String: String]
        public let entries: [Entry]

        public var epgURL: String? {
            (header["url-tvg"] ?? header["x-tvg-url"])?
                .split(separator: ",").first
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    public enum Kind: Sendable { case live, video, radio }

    public static func parse(_ text: String) -> Playlist {
        var header: [String: String] = [:]
        var entries: [Entry] = []
        var pendingInfo: String?
        var pendingGroup: String?
        text.enumerateLines { raw, _ in
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            if line.isEmpty { return }
            if line.hasPrefix("#EXTM3U") {
                header = parseAttributes(String(line.dropFirst("#EXTM3U".count)))
            } else if line.hasPrefix("#EXTINF:") {
                pendingInfo = String(line.dropFirst("#EXTINF:".count))
                pendingGroup = nil
            } else if line.hasPrefix("#EXTGRP:") {
                pendingGroup = line.dropFirst("#EXTGRP:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("#") {
                // #EXTVLCOPT and other directives
            } else {
                entries.append(toEntry(info: pendingInfo, extGroup: pendingGroup, url: line))
                pendingInfo = nil
                pendingGroup = nil
            }
        }
        return Playlist(header: header, entries: entries)
    }

    private static func toEntry(info: String?, extGroup: String?, url: String) -> Entry {
        guard let info else { return Entry(name: nameFromURL(url), url: url, attributes: [:], group: extGroup) }
        let chars = Array(info)
        let comma = indexOfUnquotedComma(chars)
        let attrsPart = comma.map { String(chars[..<$0]) } ?? info
        let title = comma.map { String(chars[($0 + 1)...]).trimmingCharacters(in: .whitespaces) } ?? ""
        let attrs = parseAttributes(attrsPart)
        let name = title.isEmpty ? (attrs["tvg-name"] ?? nameFromURL(url)) : title
        let group = attrs["group-title"].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? extGroup
        return Entry(name: name, url: url, attributes: attrs, group: group)
    }

    /// `key="value with spaces, commas" key2=value2` → map (keys lower-cased).
    static func parseAttributes(_ text: String) -> [String: String] {
        let s = Array(text)
        var out: [String: String] = [:]
        var i = 0
        let n = s.count
        while i < n {
            while i < n && s[i].isWhitespace { i += 1 }
            let keyStart = i
            while i < n && s[i] != "=" && !s[i].isWhitespace { i += 1 }
            let key = String(s[keyStart..<i])
            guard i < n, s[i] == "=" else { if i == keyStart { i += 1 }; continue }
            i += 1
            var value: String
            if i < n && (s[i] == "\"" || s[i] == "'") {
                let quote = s[i]
                i += 1
                let start = i
                while i < n && s[i] != quote { i += 1 }
                value = String(s[start..<min(i, n)])
                i += 1
            } else {
                let start = i
                while i < n && !s[i].isWhitespace { i += 1 }
                value = String(s[start..<i])
            }
            value = value.trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { out[key.lowercased()] = value }
        }
        return out
    }

    private static func indexOfUnquotedComma(_ s: [Character]) -> Int? {
        var quote: Character?
        for (i, c) in s.enumerated() {
            if let q = quote {
                if c == q { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "," {
                return i
            }
        }
        return nil
    }

    private static let videoExtensions: Set<String> = ["mp4", "mkv", "avi", "mov", "m4v", "webm", "wmv", "flv", "mpg", "mpeg"]
    private static let audioExtensions: Set<String> = ["mp3", "aac", "ogg", "oga", "opus", "flac", "m4a", "wav"]

    /// Playlists mix live channels, videos and radio. Explicit markers win (`radio="true"`, Xtream
    /// `/movie/` and `/series/` paths), then the file extension, then a "Radio" group name.
    public static func kind(_ entry: Entry) -> Kind {
        if entry.attributes["radio"]?.lowercased() == "true" { return .radio }
        let path = String(entry.url.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?.lowercased() ?? ""
        if path.contains("/movie/") || path.contains("/series/") { return .video }
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        let ext = last.contains(".") ? String(last.split(separator: ".").last ?? "") : ""
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .radio }
        if let g = entry.group, g.range(of: #"\bradio\b"#, options: [.regularExpression, .caseInsensitive]) != nil { return .radio }
        return .live
    }

    public static func nameFromURL(_ url: String) -> String {
        let path = url.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? url
        var trimmed = path
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        let last = trimmed.split(separator: "/").last.map(String.init) ?? ""
        let base = last.contains(".") ? String(last[..<last.lastIndex(of: ".")!]) : last
        return base.trimmingCharacters(in: .whitespaces).isEmpty ? "Stream" : base
    }
}
