import Foundation

/// Cuts a continuous MPEG-TS stream (what most IPTV providers send) into HLS segments, so Apple's
/// player, which plays TS only inside HLS, can play it. Segments start at a video keyframe with
/// the PAT and PMT in front, and their lengths come from the stream's own timestamps (PTS).
///
/// Not thread-safe: `TSRelay` serialises access.
public final class TSSegmenter {
    public struct Segment: Sendable {
        public let sequence: Int
        public let duration: Double
        public let data: Data
        public let discontinuity: Bool
    }

    public let targetDuration: Double
    public let maxSegments: Int
    public private(set) var segments: [Segment] = []
    public private(set) var maxDuration: Double = 0
    /// Bytes of the stream seen so far (the relay's progress indicator).
    public private(set) var bytesIn = 0

    private let clock: () -> Double
    private var buffer: [UInt8] = []
    private var readOffset = 0

    private var pmtPID: Int?
    private var patPacket: [UInt8]?
    private var pmtPacket: [UInt8]?
    private var timingPID: Int?
    private var timingIsVideo = false
    private var videoStreamType: UInt8 = 0

    private var started = false
    private var current: [UInt8] = []
    private var currentStartPTS: Int64?
    private var currentStartTime: Double = 0
    private var nextSequence = 0
    private var pendingDiscontinuity = false
    private var discontinuities: [Int] = []

    public init(targetDuration: Double = 2, maxSegments: Int = 10, clock: @escaping () -> Double = { Date().timeIntervalSince1970 }) {
        self.targetDuration = targetDuration
        self.maxSegments = maxSegments
        self.clock = clock
    }

    /// Bytes from the source, in any chunk sizes.
    public func feed(_ data: Data) {
        bytesIn += data.count
        buffer.append(contentsOf: data)
        while buffer.count - readOffset >= Self.packetSize {
            if buffer[readOffset] != 0x47 {
                // Lost sync: skip to the next byte that starts a run of packets.
                var i = readOffset + 1
                while i < buffer.count {
                    if buffer[i] == 0x47 && (i + Self.packetSize >= buffer.count || buffer[i + Self.packetSize] == 0x47) { break }
                    i += 1
                }
                readOffset = i
                continue
            }
            handle(Array(buffer[readOffset..<(readOffset + Self.packetSize)]))
            readOffset += Self.packetSize
        }
        if readOffset > 0 {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }

    /// The source reconnected: what follows is a new stream (new timestamps, maybe new PIDs).
    public func markDiscontinuity() {
        started = false
        current = []
        currentStartPTS = nil
        buffer = []
        readOffset = 0
        pmtPID = nil
        patPacket = nil
        pmtPacket = nil
        timingPID = nil
        pendingDiscontinuity = !segments.isEmpty
    }

    public func segment(_ sequence: Int) -> Segment? { segments.first { $0.sequence == sequence } }

    /// A live HLS media playlist of the newest `window` segments, or nil before there are any.
    public func playlist(window: Int = 6) -> String? {
        guard !segments.isEmpty else { return nil }
        let list = segments.suffix(window)
        let first = list.first!.sequence
        let target = max(Int(maxDuration.rounded(.up)), Int(targetDuration.rounded(.up)))
        var s = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:\(first)\n"
        let droppedDiscontinuities = discontinuities.filter { $0 < first }.count
        if droppedDiscontinuities > 0 { s += "#EXT-X-DISCONTINUITY-SEQUENCE:\(droppedDiscontinuities)\n" }
        for seg in list {
            if seg.discontinuity { s += "#EXT-X-DISCONTINUITY\n" }
            s += "#EXTINF:\(String(format: "%.3f", seg.duration)),\nseg\(seg.sequence).ts\n"
        }
        return s
    }

    // MARK: - Packets

    static let packetSize = 188
    private static let videoTypes: Set<UInt8> = [0x01, 0x02, 0x10, 0x1B, 0x24]
    private static let audioTypes: Set<UInt8> = [0x03, 0x04, 0x0F, 0x11, 0x81, 0x87]

    private func handle(_ p: [UInt8]) {
        let pid = Int(p[1] & 0x1F) << 8 | Int(p[2])
        let pusi = p[1] & 0x40 != 0
        let afc = (p[3] >> 4) & 0x03
        var payload = 4
        var randomAccess = false
        if afc & 0x02 != 0 {
            let afLength = Int(p[4])
            if afLength > 0 { randomAccess = p[5] & 0x40 != 0 }
            payload = 5 + afLength
        }
        let hasPayload = afc & 0x01 != 0 && payload < Self.packetSize

        if pid == 0 {
            patPacket = p
            if pusi && hasPayload, let pmt = Self.parsePAT(p, payload) {
                if pmt != pmtPID { pmtPID = pmt; timingPID = nil }
            }
        } else if let pmt = pmtPID, pid == pmt {
            pmtPacket = p
            if pusi && hasPayload && timingPID == nil, let found = Self.parsePMT(p, payload) {
                timingPID = found.0
                videoStreamType = found.1
                timingIsVideo = Self.videoTypes.contains(found.1)
            }
        }

        if pid == timingPID && pusi && hasPayload {
            let pts = Self.parsePTS(p, payload)
            let key = randomAccess || (timingIsVideo && Self.containsKeyframe(p, payload, streamType: videoStreamType))
            if !started {
                guard key || !timingIsVideo, let pat = patPacket, let pmt = pmtPacket else { return }
                startSegment(pat: pat, pmt: pmt, pts: pts)
            } else {
                let elapsed = duration(to: pts)
                let jumped = elapsed > 30 || elapsed < 0
                if jumped || (elapsed >= targetDuration && (key || !timingIsVideo)) || elapsed >= targetDuration * 3 {
                    finishSegment(duration: jumped ? targetDuration : elapsed)
                    if let pat = patPacket, let pmt = pmtPacket { startSegment(pat: pat, pmt: pmt, pts: pts) }
                }
            }
        }
        if started { current.append(contentsOf: p) }
    }

    private func startSegment(pat: [UInt8], pmt: [UInt8], pts: Int64?) {
        started = true
        current = pat + pmt
        currentStartPTS = pts
        currentStartTime = clock()
    }

    private func duration(to pts: Int64?) -> Double {
        if let pts, let start = currentStartPTS {
            let ticks = (pts - start) & ((1 << 33) - 1) // 33-bit wrap
            if ticks > (1 << 32) { return -1 } // went backwards
            return Double(ticks) / 90_000
        }
        return clock() - currentStartTime
    }

    private func finishSegment(duration: Double) {
        let seg = Segment(sequence: nextSequence, duration: max(duration, 0.1), data: Data(current), discontinuity: pendingDiscontinuity)
        if pendingDiscontinuity { discontinuities.append(nextSequence) }
        pendingDiscontinuity = false
        nextSequence += 1
        segments.append(seg)
        maxDuration = max(maxDuration, seg.duration)
        if segments.count > maxSegments { segments.removeFirst(segments.count - maxSegments) }
        current = []
    }

    static func section(_ p: [UInt8], _ payload: Int) -> Int? {
        let s = payload + 1 + Int(p[payload]) // pointer field
        return s + 3 < packetSize ? s : nil
    }

    /// The first programme's PMT PID.
    static func parsePAT(_ p: [UInt8], _ payload: Int) -> Int? {
        guard let s = section(p, payload), p[s] == 0x00 else { return nil }
        let length = Int(p[s + 1] & 0x0F) << 8 | Int(p[s + 2])
        let end = min(s + 3 + length - 4, packetSize)
        var i = s + 8
        while i + 4 <= end {
            let program = Int(p[i]) << 8 | Int(p[i + 1])
            let pid = Int(p[i + 2] & 0x1F) << 8 | Int(p[i + 3])
            if program != 0 { return pid }
            i += 4
        }
        return nil
    }

    /// The PID to time segments by: the first video stream, else the first audio stream.
    static func parsePMT(_ p: [UInt8], _ payload: Int) -> (Int, UInt8)? {
        guard let s = section(p, payload), p[s] == 0x02, s + 12 < packetSize else { return nil }
        let length = Int(p[s + 1] & 0x0F) << 8 | Int(p[s + 2])
        let programInfo = Int(p[s + 10] & 0x0F) << 8 | Int(p[s + 11])
        let end = min(s + 3 + length - 4, packetSize)
        var i = s + 12 + programInfo
        var audio: (Int, UInt8)?
        var other: (Int, UInt8)?
        while i + 5 <= end {
            let type = p[i]
            let pid = Int(p[i + 1] & 0x1F) << 8 | Int(p[i + 2])
            let infoLength = Int(p[i + 3] & 0x0F) << 8 | Int(p[i + 4])
            if videoTypes.contains(type) { return (pid, type) }
            if audio == nil && audioTypes.contains(type) { audio = (pid, type) }
            if other == nil { other = (pid, type) }
            i += 5 + infoLength
        }
        return audio ?? other
    }

    static func parsePTS(_ p: [UInt8], _ payload: Int) -> Int64? {
        let o = payload
        guard o + 14 <= packetSize, p[o] == 0, p[o + 1] == 0, p[o + 2] == 1, p[o + 7] & 0x80 != 0 else { return nil }
        let b = p[(o + 9)...(o + 13)]
        let b0 = Int64(b[b.startIndex] & 0x0E), b1 = Int64(b[b.startIndex + 1]), b2 = Int64(b[b.startIndex + 2] & 0xFE)
        let b3 = Int64(b[b.startIndex + 3]), b4 = Int64(b[b.startIndex + 4])
        return b0 << 29 | b1 << 22 | b2 << 14 | b3 << 7 | b4 >> 1
    }

    /// Looks for the start of a keyframe in the first packet of a video PES: an H.264 IDR or SPS,
    /// an HEVC IRAP/VPS/SPS, or an MPEG-2 sequence header.
    static func containsKeyframe(_ p: [UInt8], _ payload: Int, streamType: UInt8) -> Bool {
        var i = payload
        if i + 9 <= packetSize, p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 { i += 9 + Int(p[i + 8]) } // skip PES header
        while i + 3 < packetSize {
            if p[i] == 0, p[i + 1] == 0, p[i + 2] == 1 {
                let b = p[i + 3]
                switch streamType {
                case 0x1B:
                    let nal = b & 0x1F
                    if nal == 5 || nal == 7 { return true }
                case 0x24:
                    let nal = (b >> 1) & 0x3F
                    if (16...21).contains(nal) || (32...34).contains(nal) { return true }
                case 0x01, 0x02:
                    if b == 0xB3 || b == 0xB8 { return true }
                default: break
                }
                i += 3
            } else {
                i += 1
            }
        }
        return false
    }
}
