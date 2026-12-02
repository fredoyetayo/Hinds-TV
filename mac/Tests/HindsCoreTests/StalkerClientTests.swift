import Foundation
import XCTest
@testable import HindsCore

/// A fake portal behind URLProtocol: answers by `action`, records requests.
final class MockPortal: URLProtocol {
    final class State: @unchecked Sendable {
        let lock = NSLock()
        var handler: ((URLRequest, [String: String]) -> (Int, String))?
        var requests: [(URLRequest, [String: String])] = []
    }

    static let state = State()

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockPortal.self]
        return config
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        Self.state.lock.lock()
        Self.state.requests.append((request, query))
        let handler = Self.state.handler
        Self.state.lock.unlock()
        let (code, body) = handler?(request, query) ?? (404, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class StalkerClientTests: XCTestCase {
    private var createLinkCalls = 0

    override func setUp() {
        createLinkCalls = 0
        MockPortal.state.requests = []
        MockPortal.state.handler = { [unowned self] request, q in
            guard request.url?.path == "/stalker_portal/server/load.php" else { return (404, "<html>no</html>") }
            switch q["action"] {
            case "handshake": return (200, #"{"js":{"token":"T1","random":"r"}}"#)
            case "get_profile": return (200, #"{"js":{"id":"1","status":0,"timeslot":"60"}}"#)
            case "get_all_channels":
                return (200, #"{"js":{"data":[{"id":"2","name":"ITV","number":"3","cmd":"ffmpeg http://localhost/ch/2","tv_genre_id":"5"},"#
                    + #"{"id":"1","name":"BBC One","number":1,"cmd":"ffmpeg http://localhost/ch/1","tv_genre_id":"5","logo":"bbc.png"}]}}"#)
            case "get_genres": return (200, #"{"js":[{"id":"*","title":"All"},{"id":"5","title":"UK"}]}"#)
            case "create_link":
                self.createLinkCalls += 1
                if self.createLinkCalls == 1 {
                    return (200, #"{"js":{"error":"nothing_to_play"},"text":"Storage connection timeout"}"#)
                }
                return (200, #"{"js":{"cmd":"ffmpeg http://localhost/play/live.php?stream=1&extension=ts"}}"#)
            case "get_main_info": return (200, #"{"js":{"end_date":"2026-10-23 00:00:00","tariff_plan":"Full"}}"#)
            default: return (200, #"{"js":[]}"#)
            }
        }
    }

    private func client() -> StalkerClient {
        StalkerClient(profile: PortalProfile(portalURL: "http://portal.test/stalker_portal/c/", mac: "00:1A:79:00:00:01"),
                      configuration: MockPortal.configuration())
    }

    func testConnectsLoadsChannelsAndGroups() async throws {
        let c = client()
        let source = StalkerSource(client: c)
        let loaded = try await source.loadChannels()
        XCTAssertEqual(loaded.channels.map(\.name), ["BBC One", "ITV"])
        XCTAssertEqual(loaded.channels.first?.logo, "http://portal.test/stalker_portal/misc/logos/320/bbc.png")
        XCTAssertEqual(loaded.groups, [ChannelGroup(id: "5", title: "UK")])
        let endpoint = await c.currentEndpoint
        let token = await c.currentToken
        XCTAssertEqual(endpoint, "http://portal.test/stalker_portal/server/load.php")
        XCTAssertEqual(token, "T1")

        let channelsRequest = MockPortal.state.requests.first { $0.1["action"] == "get_all_channels" }!.0
        XCTAssertEqual(channelsRequest.value(forHTTPHeaderField: "Authorization"), "Bearer T1")
        XCTAssertEqual(channelsRequest.value(forHTTPHeaderField: "Cookie"), "mac=00%3A1A%3A79%3A00%3A00%3A01; stb_lang=en; timezone=Europe%2FLondon")
        XCTAssertEqual(channelsRequest.value(forHTTPHeaderField: "Referer"), "http://portal.test/stalker_portal/c/")
    }

    func testStorageTimeoutIsRetriedOnceAndLocalhostRewritten() async throws {
        let url = try await client().streamURL(cmd: "ffmpeg http://localhost/ch/1")
        XCTAssertEqual(url, "http://portal.test/play/live.php?stream=1&extension=ts")
        XCTAssertEqual(createLinkCalls, 2)
    }

    func testAccountInfo() async throws {
        let info = try await client().accountInfo()
        XCTAssertEqual(info, AccountInfo(expiry: "2026-10-23 00:00:00", plan: "Full"))
    }

    func testBlockedDevice() async {
        MockPortal.state.handler = { _, q in
            q["action"] == "handshake" ? (200, #"{"js":{"token":"T"}}"#) : (200, #"{"js":{"status":1,"msg":"MAC not registered"}}"#)
        }
        do {
            _ = try await client().connect()
            XCTFail("should throw")
        } catch {
            XCTAssertEqual(error as? HindsError, .blocked("MAC not registered"))
        }
    }
}
