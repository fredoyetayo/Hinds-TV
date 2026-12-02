import Foundation
import XCTest
@testable import HindsCore

/// Builds a synthetic MPEG-TS stream: PAT, PMT (H.264 video on 0x101, MP3 audio on 0x102), and 25
/// video frames a second with an SPS (keyframe) every `gop` frames.
struct TSBuilder {
    static let pmtPID = 0x100, videoPID = 0x101, audioPID = 0x102

    static func packet(pid: Int, pusi: Bool, payload: [UInt8], randomAccess: Bool = false) -> [UInt8] {
        var p = [UInt8](repeating: 0xFF, count: 188)
        p[0] = 0x47
        p[1] = (pusi ? 0x40 : 0) | UInt8((pid >> 8) & 0x1F)
        p[2] = UInt8(pid & 0xFF)
        if payload.count == 184 && !randomAccess {
            p[3] = 0x10
            p.replaceSubrange(4..<188, with: payload)
        } else {
            precondition(payload.count <= 182)
            let afLength = 183 - payload.count
            p[3] = 0x30
            p[4] = UInt8(afLength)
            p[5] = randomAccess ? 0x40 : 0x00
            p.replaceSubrange((5 + afLength)..<188, with: payload)
        }
        return p
    }

    static var pat: [UInt8] {
        packet(pid: 0, pusi: true, payload: [0x00, 0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
                                             0x00, 0x01, 0xE1, 0x00, 0, 0, 0, 0])
    }

    static var pmt: [UInt8] {
        packet(pid: pmtPID, pusi: true, payload: [0x00, 0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00, 0xE1, 0x01, 0xF0, 0x00,
                                                  0x1B, 0xE1, 0x01, 0xF0, 0x00, 0x0F, 0xE1, 0x02, 0xF0, 0x00, 0, 0, 0, 0])
    }

    static func ptsBytes(_ pts: Int64) -> [UInt8] {
        [UInt8(0x21 | ((pts >> 29) & 0x0E)), UInt8((pts >> 22) & 0xFF), UInt8(((pts >> 14) & 0xFE) | 1),
         UInt8((pts >> 7) & 0xFF), UInt8(((pts << 1) & 0xFE) | 1)]
    }

    static func videoFrame(pts: Int64, key: Bool) -> [UInt8] {
        let header: [UInt8] = [0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 0x05]
        let nal: UInt8 = key ? 0x67 : 0x41
        let es: [UInt8] = [0, 0, 0, 1, 0x09, 0xF0, 0, 0, 0, 1, nal, 0x42]
        let pes = header + ptsBytes(pts) + es
        var out = packet(pid: videoPID, pusi: true, payload: pes)
        for _ in 0..<3 { out += packet(pid: videoPID, pusi: false, payload: [UInt8](repeating: 0, count: 184)) }
        let audioHeader: [UInt8] = [0, 0, 1, 0xC0, 0, 0, 0x80, 0x80, 0x05]
        out += packet(pid: audioPID, pusi: true, payload: audioHeader + ptsBytes(pts))
        return out
    }

    /// `seconds` of stream from `startPTS`.
    static func stream(seconds: Int, gop: Int = 50, startPTS: Int64 = 90_000) -> [UInt8] {
        var out: [UInt8] = []
        for f in 0..<(seconds * 25) {
            if f % gop == 0 { out += pat + pmt }
            out += videoFrame(pts: startPTS + Int64(f) * 3600, key: f % gop == 0)
        }
        return out
    }
}

final class TSSegmenterTests: XCTestCase {
    func testCutsAtKeyframesByTimestamp() {
        let s = TSSegmenter(targetDuration: 2)
        s.feed(Data(TSBuilder.stream(seconds: 6)))
        XCTAssertEqual(s.segments.count, 2)
        XCTAssertEqual(s.segments.map(\.duration), [2.0, 2.0])
        for seg in s.segments {
            let b = [UInt8](seg.data)
            XCTAssertEqual(b.count % 188, 0)
            XCTAssertEqual(b[0], 0x47)
            XCTAssertEqual(Int(b[1] & 0x1F) << 8 | Int(b[2]), 0, "segments start with the PAT")
            XCTAssertEqual(Int(b[189] & 0x1F) << 8 | Int(b[190]), TSBuilder.pmtPID, "then the PMT")
        }
        let playlist = s.playlist()!
        XCTAssertTrue(playlist.contains("#EXT-X-TARGETDURATION:2"))
        XCTAssertTrue(playlist.contains("#EXT-X-MEDIA-SEQUENCE:0"))
        XCTAssertTrue(playlist.contains("#EXTINF:2.000,\nseg0.ts"))
        XCTAssertTrue(playlist.contains("seg1.ts"))
        XCTAssertFalse(playlist.contains("#EXT-X-ENDLIST"), "a live playlist")
    }

    func testRecoversSyncAndAcceptsAnyChunkSize() {
        let s = TSSegmenter(targetDuration: 2)
        let bytes = [UInt8]("garbage!".utf8) + TSBuilder.stream(seconds: 5)
        var i = 0
        while i < bytes.count {
            let n = min(1000, bytes.count - i)
            s.feed(Data(bytes[i..<(i + n)]))
            i += n
        }
        XCTAssertEqual(s.segments.count, 2)
    }

    func testWaitsForTheFirstKeyframe() {
        let s = TSSegmenter(targetDuration: 2)
        // Joins mid-GOP: the first 10 frames have no keyframe and are dropped.
        var bytes = TSBuilder.pat + TSBuilder.pmt
        for f in 1..<10 { bytes += TSBuilder.videoFrame(pts: Int64(f) * 3600, key: false) }
        bytes += TSBuilder.stream(seconds: 5, startPTS: 36_000)
        s.feed(Data(bytes))
        XCTAssertEqual(s.segments.first?.duration, 2.0)
    }

    func testLongGOPsAreCutAnyway() {
        let s = TSSegmenter(targetDuration: 2)
        s.feed(Data(TSBuilder.stream(seconds: 20, gop: 500)))
        XCTAssertGreaterThanOrEqual(s.segments.count, 3)
        XCTAssertTrue(s.segments.allSatisfy { $0.duration <= 6.0 })
    }

    func testDiscontinuityAfterReconnect() {
        let s = TSSegmenter(targetDuration: 2, maxSegments: 10)
        s.feed(Data(TSBuilder.stream(seconds: 5)))
        s.markDiscontinuity()
        s.feed(Data(TSBuilder.stream(seconds: 5, startPTS: 5_000_000)))
        let playlist = s.playlist(window: 10)!
        XCTAssertTrue(playlist.contains("#EXT-X-DISCONTINUITY\n#EXTINF:2.000,\nseg2.ts"))
    }

    func testWindowSlides() {
        let s = TSSegmenter(targetDuration: 2, maxSegments: 4)
        s.feed(Data(TSBuilder.stream(seconds: 21)))
        XCTAssertEqual(s.segments.count, 4)
        XCTAssertEqual(s.segments.first?.sequence, 6)
        XCTAssertTrue(s.playlist(window: 3)!.contains("#EXT-X-MEDIA-SEQUENCE:7"))
        XCTAssertNil(s.segment(0))
        XCTAssertNotNil(s.segment(9))
    }
}
