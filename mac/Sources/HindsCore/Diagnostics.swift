import Foundation

/// A short in-memory record of what the portal and the player said recently, for Settings →
/// Diagnostics. Everything passes through `redact` first: MACs, tokens, serials and signatures
/// never reach the screen. Nothing is written to disk.
public final class Diagnostics: @unchecked Sendable {
    public struct Entry: Identifiable, Sendable {
        public let id = UUID()
        public let at: Date
        public let area: String
        public let message: String
    }

    public static let shared = Diagnostics()

    private static let maxEntries = 80
    private static let maxMessage = 240
    private let lock = NSLock()
    private var entries: [Entry] = []

    public func add(_ area: String, _ message: String) {
        let entry = Entry(at: Date(), area: area, message: String(Diagnostics.redact(message).prefix(Diagnostics.maxMessage)))
        lock.lock()
        entries.append(entry)
        if entries.count > Diagnostics.maxEntries { entries.removeFirst(entries.count - Diagnostics.maxEntries) }
        lock.unlock()
    }

    /// Newest first.
    public func recent() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries.reversed()
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    // swiftlint:disable force_try
    private static let macPattern = try! NSRegularExpression(
        pattern: #"(?i)\b[0-9a-f]{2}([:%3A-]{1,3}[0-9a-f]{2}){5}\b"#)
    private static let secretParams = try! NSRegularExpression(
        pattern: #"(?i)\b(mac|token|play_token|sn|device_id|device_id2|signature|password|login|username|uid|key)=([^&\s"',]+)"#)
    private static let secretJSON = try! NSRegularExpression(
        pattern: #"(?i)"(token|play_token|mac|sn|stb_sn|serial_number|device_id|device_id2|signature|password|login|random|fname|name_full|ls|ip|email|phone_number)"\s*:\s*("[^"]*"|[^,}\s]+)"#)
    private static let bearer = try! NSRegularExpression(pattern: #"(?i)Bearer\s+\S+"#)
    // swiftlint:enable force_try

    /// Removes anything that identifies the account or device.
    public static func redact(_ text: String) -> String {
        var s = text
        s = replace(secretJSON, in: s, with: "\"$1\":\"…\"")
        s = replace(secretParams, in: s, with: "$1=…")
        s = replace(bearer, in: s, with: "Bearer …")
        s = replace(macPattern, in: s, with: "••:••:••:••:••:••")
        return s
    }

    private static func replace(_ re: NSRegularExpression, in s: String, with template: String) -> String {
        re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }
}
