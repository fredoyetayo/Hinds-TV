import Foundation
import XCTest
@testable import HindsCore

final class RelayTests: XCTestCase {
    /// A TS "stream" (a file here) comes out of the local server as a live HLS playlist + segments.
    func testRelayServesHLS() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("hinds-relay-\(UUID().uuidString).ts")
        try Data(TSBuilder.stream(seconds: 9)).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let server = LocalHLSServer()
        let port = try await server.start()
        XCTAssertGreaterThan(port, 0)
        let relay = TSRelay(source: file, userAgent: "test")
        server.setRelay(relay)
        relay.start()
        defer { relay.stop() }
        try await relay.waitUntilReady(segments: 2, timeout: 10)

        let (playlist, response) = try await URLSession.shared.data(from: server.url(for: relay))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let text = String(decoding: playlist, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("#EXTM3U"))
        XCTAssertTrue(text.contains("seg0.ts"))

        let segmentURL = server.url(for: relay).deletingLastPathComponent().appendingPathComponent("seg0.ts")
        let (segment, segmentResponse) = try await URLSession.shared.data(from: segmentURL)
        XCTAssertEqual((segmentResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), "video/mp2t")
        XCTAssertEqual(segment.first, 0x47)

        let (_, missing) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/other/live.m3u8")!)
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
    }
}
