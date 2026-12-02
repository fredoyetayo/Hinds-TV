import Foundation
import XCTest
@testable import HindsCore

final class MACTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(MAC.normalize("00:1a:79:ab:cd:ef"), "00:1A:79:AB:CD:EF")
        XCTAssertEqual(MAC.normalize("001A79ABCDEF"), "00:1A:79:AB:CD:EF")
        XCTAssertEqual(MAC.normalize("00-1A-79-AB-CD-EF"), "00:1A:79:AB:CD:EF")
        XCTAssertNil(MAC.normalize("00:1A:79:AB:CD"))
        XCTAssertNil(MAC.normalize("00:1A:79:AB:CD:EG"))
    }

    func testGenerateIsAFreshMagAddress() {
        let mac = MAC.generate()
        XCTAssertTrue(mac.hasPrefix("00:1A:79:"))
        XCTAssertEqual(MAC.normalize(mac), mac)
    }

    func testMaskHidesTheMiddle() {
        XCTAssertEqual(MAC.mask("00:1A:79:12:34:56"), "00:1A:79:••:••:56")
    }
}

final class StalkerHelperTests: XCTestCase {
    func testCandidateEndpoints() throws {
        XCTAssertEqual(try StalkerClient.candidateEndpoints("http://host/c/").map(\.absoluteString),
                       ["http://host/server/load.php", "http://host/portal.php", "http://host/stalker_portal/server/load.php"])
        XCTAssertEqual(try StalkerClient.candidateEndpoints("host:8080").map(\.absoluteString),
                       ["http://host:8080/portal.php", "http://host:8080/server/load.php", "http://host:8080/stalker_portal/server/load.php"])
        XCTAssertEqual(try StalkerClient.candidateEndpoints("http://host/stalker_portal/c/").map(\.absoluteString),
                       ["http://host/stalker_portal/server/load.php", "http://host/stalker_portal/portal.php"])
        XCTAssertEqual(try StalkerClient.candidateEndpoints("https://host/x/portal.php?a=1").map(\.absoluteString),
                       ["https://host/x/portal.php"])
        XCTAssertThrowsError(try StalkerClient.candidateEndpoints("ftp://host/"))
    }

    func testReferer() {
        XCTAssertEqual(StalkerClient.referer(for: URL(string: "http://host/stalker_portal/server/load.php")!),
                       "http://host/stalker_portal/c/")
        XCTAssertEqual(StalkerClient.referer(for: URL(string: "http://host:8080/portal.php")!), "http://host:8080/c/")
    }

    func testCleanStreamURL() {
        XCTAssertEqual(StalkerClient.cleanStreamURL("ffmpeg http://h/live.php?stream=1"), "http://h/live.php?stream=1")
        XCTAssertEqual(StalkerClient.cleanStreamURL("auto  http://h/1.ts"), "http://h/1.ts")
        XCTAssertEqual(StalkerClient.cleanStreamURL("http://h/1.ts"), "http://h/1.ts")
        XCTAssertNil(StalkerClient.cleanStreamURL("ffrt2 /media/file_1.mpg"))
        XCTAssertNil(StalkerClient.cleanStreamURL(""))
    }

    func testRewriteLocalhostAndLogos() {
        let ep = URL(string: "http://portal.test:8080/stalker_portal/server/load.php")!
        XCTAssertEqual(StalkerClient.rewriteLocalhost("http://localhost/play/1.ts?x=1", ep), "http://portal.test:8080/play/1.ts?x=1")
        XCTAssertEqual(StalkerClient.rewriteLocalhost("http://cdn.test/1.ts", ep), "http://cdn.test/1.ts")
        XCTAssertEqual(StalkerClient.logoURL("bbc.png", ep), "http://portal.test:8080/stalker_portal/misc/logos/320/bbc.png")
        XCTAssertEqual(StalkerClient.logoURL("/img/a.png", ep), "http://portal.test:8080/img/a.png")
        XCTAssertEqual(StalkerClient.logoURL("https://x/a.png", ep), "https://x/a.png")
    }

    func testQueryEncodesEverythingReserved() {
        XCTAssertEqual(StalkerClient.query([("cmd", "ffmpeg http://h/a?b=1&c=2")]),
                       "cmd=ffmpeg%20http%3A%2F%2Fh%2Fa%3Fb%3D1%26c%3D2")
    }

    func testParseResponse() throws {
        func parse(_ body: String, status: Int = 200, token: Bool = true) throws -> Any {
            try StalkerClient.parseResponse(data: Data(body.utf8), status: status, path: "/p", hasToken: token,
                                            maxBytes: 1 << 20, call: "itv/create_link")
        }
        XCTAssertThrowsError(try parse(#"{"js":false}"#)) { XCTAssertEqual($0 as? HindsError, .authFailed("Authorization failed")) }
        XCTAssertThrowsError(try parse("Authorization failed.")) { XCTAssertTrue(($0 as? HindsError)?.isAuthFailed == true) }
        XCTAssertThrowsError(try parse("<html></html>")) {
            guard case .notAPortal = $0 as? HindsError else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try parse("{}", status: 458)) { XCTAssertEqual($0 as? HindsError, .throttled(458)) }
        let merged = try parse(#"{"js":{"error":"nothing_to_play"},"text":"Storage connection timeout"}"#) as? JSONObject
        XCTAssertEqual(merged?.string("text"), "Storage connection timeout")
    }

    func testTolerantJSON() throws {
        let o = try JSONSerialization.jsonObject(with: Data(#"{"a":"1","b":2,"c":true,"d":"x","e":[1,"2"],"f":"3,4"}"#.utf8)) as! JSONObject
        XCTAssertEqual(o.int("a"), 1)
        XCTAssertEqual(o.int("b"), 2)
        XCTAssertTrue(o.flag("a"))
        XCTAssertTrue(o.flag("c"))
        XCTAssertFalse(o.flag("d"))
        XCTAssertEqual(o.intArray("e"), [1, 2])
        XCTAssertEqual(o.intArray("f"), [3, 4])
        XCTAssertEqual(itemArray(["data": [["id": "1"]]]).count, 1)
    }
}

final class DiagnosticsTests: XCTestCase {
    func testRedact() {
        let s = Diagnostics.redact(#"http://h/play?mac=00:1A:79:12:34:56&token=abc {"token":"xyz","ls":"123"} Bearer qq 00:1A:79:AB:CD:EF"#)
        XCTAssertFalse(s.contains("abc"))
        XCTAssertFalse(s.contains("xyz"))
        XCTAssertFalse(s.contains("123\""))
        XCTAssertFalse(s.contains("qq"))
        XCTAssertFalse(s.contains("AB:CD:EF"))
        XCTAssertFalse(s.contains("12:34:56"))
    }
}

final class M3UTests: XCTestCase {
    let sample = """
    \u{FEFF}#EXTM3U url-tvg="http://epg.test/guide.xml.gz,http://other"
    #EXTINF:-1 tvg-id="bbc1.uk" tvg-logo="http://l/bbc.png" group-title="UK, Entertainment",BBC One
    http://s/1.ts
    #EXTINF:-1,Film Night
    #EXTGRP:Movies
    http://s/movie/7.mp4
    #EXTINF:-1 radio="true",Radio X
    http://s/radiox
    #EXTVLCOPT:http-user-agent=VLC
    http://s/bare.m3u8
    """

    func testParse() {
        let p = M3UParser.parse(sample)
        XCTAssertEqual(p.epgURL, "http://epg.test/guide.xml.gz")
        XCTAssertEqual(p.entries.count, 4)
        XCTAssertEqual(p.entries[0].name, "BBC One")
        XCTAssertEqual(p.entries[0].group, "UK, Entertainment")
        XCTAssertEqual(p.entries[0].attributes["tvg-id"], "bbc1.uk")
        XCTAssertEqual(p.entries[1].group, "Movies")
        XCTAssertEqual(p.entries[3].name, "bare")
        XCTAssertEqual(p.entries.map(M3UParser.kind), [.live, .video, .radio, .live])
    }

    func testPlaylistSourceSplitsAndKeepsIDsUnique() {
        let text = sample + "\n#EXTINF:-1 group-title=\"UK, Entertainment\",BBC One\nhttp://s/1b.ts\n"
        let source = PlaylistSource(playlistURL: "http://s/list.m3u", guideURL: nil)
        let built = source.build(M3UParser.parse(text))
        XCTAssertEqual(built.channels.count, 3)
        XCTAssertEqual(Set(built.channels.map(\.id)).count, 3)
        XCTAssertEqual(built.groups.map(\.title), ["UK, Entertainment"])
    }
}

final class XMLTVTests: XCTestCase {
    let guide = """
    <?xml version="1.0" encoding="UTF-8"?>
    <tv>
      <channel id="bbc1.uk"><display-name>BBC One</display-name></channel>
      <channel id="itv"><display-name>ITV 1</display-name></channel>
      <programme start="20260101120000 +0000" stop="20260101130000 +0000" channel="bbc1.uk"><title>News</title><desc>Today's news.</desc></programme>
      <programme start="20260101130000 +0100" stop="20260101140000 +0100" channel="itv"><title>Quiz &amp; Tea</title></programme>
      <programme start="20250101120000 +0000" stop="20250101130000 +0000" channel="bbc1.uk"><title>Old</title></programme>
    </tv>
    """

    func testParseTime() {
        XCTAssertEqual(XMLTVParser.parseTime("20260101120000 +0000"), 1_767_268_800)
        XCTAssertEqual(XMLTVParser.parseTime("20260101130000 +0100"), 1_767_268_800)
        XCTAssertEqual(XMLTVParser.parseTime("20260101120000"), 1_767_268_800)
        XCTAssertNil(XMLTVParser.parseTime("2026"))
    }

    func testParseMatchesByIDThenName() {
        let refs = [XMLTVParser.ChannelRef(channelID: "a", epgID: "BBC1.uk", name: "BBC One HD"),
                    XMLTVParser.ChannelRef(channelID: "b", epgID: nil, name: "itv 1")]
        let result = XMLTVParser(from: 1_767_000_000, to: 1_768_000_000).parse(Data(guide.utf8), channels: refs)
        XCTAssertEqual(result["a"]?.map(\.title), ["News"])
        XCTAssertEqual(result["a"]?.first?.description, "Today's news.")
        XCTAssertEqual(result["b"]?.map(\.title), ["Quiz & Tea"])
    }

    func testGzipGuide() throws {
        let raw = Data(guide.utf8)
        let deflated = try (raw as NSData).compressed(using: .zlib) as Data
        var gz = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3])
        gz.append(deflated)
        gz.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0]) // CRC + size (not checked)
        XCTAssertTrue(Gzip.isGzip(gz))
        XCTAssertEqual(Gzip.decompress(gz), raw)
    }
}
