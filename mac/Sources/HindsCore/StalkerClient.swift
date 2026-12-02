import Foundation

/// Native client for Stalker/Ministra middleware portals (the "MAC portal" API that MAG boxes and
/// STB Emu use). It talks to the portal's JSON API directly. The same protocol as the Android
/// app's client (docs/RESEARCH.md §6), written for Swift; clean-room, no GPL code.
///
/// The session token is renewed transparently, at most once a minute, when the portal says it
/// expired.
public actor StalkerClient {
    public let profile: PortalProfile
    private let session: URLSession
    private let probeSession: URLSession

    private var endpoint: URL?
    private var token: String?
    private var lastAuthAt = Date.distantPast
    private var authTask: Task<StalkerSession, Error>?
    public private(set) var stalkerSession: StalkerSession?

    public init(profile: PortalProfile, knownEndpoint: String? = nil, knownToken: String? = nil,
                configuration: URLSessionConfiguration = .ephemeral) {
        self.profile = profile
        let config = configuration
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
        let probe = config.copy() as! URLSessionConfiguration // swiftlint:disable:this force_cast
        probe.timeoutIntervalForRequest = 12
        probeSession = URLSession(configuration: probe)
        let known = knownEndpoint.flatMap { URL(string: $0) }
        endpoint = known
        token = known == nil ? nil : knownToken
    }

    /// The token and endpoint to keep between launches, so the next start skips the handshake.
    public var currentToken: String? { token }
    public var currentEndpoint: String? { endpoint?.absoluteString }

    /// Finds the API endpoint (if not known yet), then handshake + get_profile.
    @discardableResult
    public func connect() async throws -> StalkerSession { try await authenticate() }

    // MARK: - Live TV

    public func genres() async throws -> [ChannelGroup] {
        try await authed { ep, tok in
            itemArray(try await self.request(ep, tok, [("type", "itv"), ("action", "get_genres")])).compactMap { o in
                guard let id = o.string("id"), id != "*" else { return nil } // "*" is the portal's own "All"
                return ChannelGroup(id: id, title: o.string("title") ?? o.string("alias") ?? id)
            }
        }
    }

    /// Full channel list: `get_all_channels`, falling back to paging `get_ordered_list`.
    public func channels() async throws -> [Channel] {
        try await authed { ep, tok in
            var raw: [JSONObject] = []
            do {
                raw = itemArray(try await self.request(ep, tok, [("type", "itv"), ("action", "get_all_channels")]))
            } catch let e as HindsError {
                switch e {
                case .badResponse, .serverError: raw = []
                default: throw e
                }
            }
            if raw.isEmpty { raw = try await self.orderedListAllPages(ep, tok, type: "itv") }
            var seen = Set<String>()
            return raw.compactMap { Self.parseChannel($0, ep) }
                .filter { seen.insert($0.id).inserted }
                .sorted { a, b in
                    let na = a.number > 0 ? a.number : Int.max, nb = b.number > 0 ? b.number : Int.max
                    return na != nb ? na < nb : a.name.lowercased() < b.name.lowercased()
                }
        }
    }

    /// A playable URL for a channel. Always asks the portal (`create_link`), because many hand out
    /// short-lived tokenised links; falls back to the raw `cmd` if the portal can't make one.
    public func streamURL(cmd: String) async throws -> String {
        do {
            return try await createLink(type: "itv", cmd: cmd, series: nil)
        } catch let e as HindsError {
            switch e {
            case .badResponse, .serverError:
                if let url = Self.cleanStreamURL(cmd) { return url }
                throw e
            default: throw e
            }
        }
    }

    /// `create_link` for any module (`itv`, `vod`, `radio`). `series` is the episode number for
    /// series stored as one VOD item; films must send it empty (`series=0` gives nothing_to_play).
    public func createLink(type: String, cmd: String, series: Int?) async throws -> String {
        do {
            return try await createLinkOnce(type: type, cmd: cmd, series: series)
        } catch let e as HindsError where e.isStorageTimeout {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return try await createLinkOnce(type: type, cmd: cmd, series: series)
        }
    }

    private func createLinkOnce(type: String, cmd: String, series: Int?) async throws -> String {
        try await authed { ep, tok in
            let js = try await self.request(ep, tok, [
                ("type", type), ("action", "create_link"), ("cmd", cmd), ("series", series.map(String.init) ?? ""),
                ("forced_storage", "undefined"), ("disable_ad", "0"), ("download", "0"), ("force_ch_link_check", "0"),
            ])
            let obj = js as? JSONObject
            if let error = obj?.string("error") { throw HindsError.streamUnavailable(reason: error, detail: obj?.string("text")) }
            let raw = obj?.string("cmd") ?? obj?.string("url") ?? (js as? String)
            guard let url = raw.flatMap(Self.cleanStreamURL) ?? obj.flatMap({ self.movieURL($0, ep) }) else {
                throw HindsError.badResponse("Portal returned no stream URL")
            }
            return Self.rewriteLocalhost(url, ep)
        }
    }

    /// Some portals answer a VOD create_link with only `id` + `play_token`; the URL is implied.
    nonisolated private func movieURL(_ obj: JSONObject, _ ep: URL) -> String? {
        guard let id = obj.string("id"), let playToken = obj.string("play_token"),
              var c = URLComponents(url: ep, resolvingAgainstBaseURL: false) else { return nil }
        c.percentEncodedPath = "/play/movie.php"
        c.percentEncodedQuery = Self.query([
            ("mac", profile.mac), ("stream", id.contains(".") ? id : "\(id).mp4"), ("play_token", playToken), ("type", "vod"),
        ])
        return c.url?.absoluteString
    }

    // MARK: - VOD and radio

    public func videoCategories() async throws -> [ChannelGroup] {
        try await authed { ep, tok in
            itemArray(try await self.request(ep, tok, [("type", "vod"), ("action", "get_categories")])).compactMap { o in
                guard let id = o.string("id"), id != "*" else { return nil }
                return ChannelGroup(id: id, title: o.string("title") ?? o.string("alias") ?? id)
            }
        }
    }

    /// One page (1-based) of a VOD category, newest first (or A–Z).
    public func videoPage(categoryID: String, page: Int, byName: Bool = false, search: String = "") async throws -> VideoPage {
        try await authed { ep, tok in
            var params: [(String, String)] = [
                ("type", "vod"), ("action", "get_ordered_list"), ("category", categoryID), ("genre", "*"),
                ("sortby", byName ? "name" : "added"), ("fav", "0"), ("p", String(page)),
            ]
            let q = search.trimmingCharacters(in: .whitespaces)
            if !q.isEmpty { params.append(("search", q)) }
            let js = try await self.request(ep, tok, params)
            let items = itemArray(js).compactMap { Self.parseVideo($0, categoryID, ep) }
            let obj = js as? JSONObject
            let total = obj?.int("total_items") ?? 0
            let perPage = max(obj?.int("max_page_items") ?? items.count, 1)
            return VideoPage(items: items, hasMore: !items.isEmpty && page * perPage < total)
        }
    }

    /// Seasons and episodes of a series stored the Ministra way: `movie_id` lists seasons, and
    /// `movie_id` + `season_id` lists a season's episodes. A season that carries its own `series`
    /// array is expanded directly.
    public func videoEpisodes(movieID: String) async throws -> [Episode] {
        try await authed { ep, tok in
            func list(_ seasonID: String) -> [(String, String)] {
                [("type", "vod"), ("action", "get_ordered_list"), ("movie_id", movieID),
                 ("season_id", seasonID), ("episode_id", "0"), ("p", "1")]
            }
            var out: [Episode] = []
            for (index, season) in itemArray(try await self.request(ep, tok, list("0"))).enumerated() {
                guard let seasonID = season.string("id") else { continue }
                let seasonName = season.string("name") ?? "Season \(index + 1)"
                let numbers = season.intArray("series")
                if !numbers.isEmpty, let seasonCmd = season.string("cmd") {
                    out += numbers.map { Episode(key: "\(seasonID):\($0)", title: "Episode \($0)", season: seasonName,
                                                 number: $0, stream: seasonCmd, series: $0) }
                    continue
                }
                for (i, e) in itemArray(try await self.request(ep, tok, list(seasonID))).enumerated() {
                    guard let id = e.string("id") else { continue }
                    let number = e.int("series_number") ?? e.int("number") ?? (i + 1)
                    out.append(Episode(key: "\(seasonID):\(id)", title: e.string("name") ?? "Episode \(number)",
                                       season: seasonName, number: number,
                                       stream: e.string("cmd") ?? "/media/file_\(id).mpg", series: nil))
                }
            }
            return out
        }
    }

    /// The portal's link for a video; a `cmd` that is already a URL is the fallback if it refuses.
    public func videoURL(cmd: String, series: Int?) async throws -> String {
        do {
            return try await createLink(type: "vod", cmd: cmd, series: series)
        } catch let e as HindsError {
            switch e {
            case .badResponse, .streamUnavailable:
                if let url = Self.cleanStreamURL(cmd) { return url }
                throw e
            default: throw e
            }
        }
    }

    /// Radio stations (the portal's `radio` module); empty when the portal has none.
    public func radio() async throws -> [RadioStation] {
        try await authed { ep, tok in
            var seen = Set<String>()
            return try await self.orderedListAllPages(ep, tok, type: "radio").compactMap { o -> RadioStation? in
                guard let id = o.string("id"), let cmd = o.string("cmd") else { return nil }
                return RadioStation(id: id, name: o.string("name") ?? "Station \(id)", number: o.int("number") ?? 0,
                                    logo: o.string("logo").flatMap { Self.logoURL($0, ep) }, stream: cmd)
            }.filter { seen.insert($0.id).inserted }
        }
    }

    /// Addresses to try for a station, best first: the portal's own link, then the `cmd` itself.
    public func radioURLs(cmd: String) async throws -> [String] {
        let direct = Self.cleanStreamURL(cmd).flatMap { $0.contains("://localhost") || $0.contains("://127.0.0.1") ? nil : $0 }
        var linked: String?
        do {
            linked = try await createLink(type: "radio", cmd: cmd, series: nil)
        } catch {
            if direct == nil { throw error }
        }
        var out: [String] = []
        for u in [linked, direct].compactMap({ $0 }) where !out.contains(u) { out.append(u) }
        return out
    }

    /// Programme guide for every channel for the next `periodHours`, keyed by portal channel id.
    public func epg(periodHours: Int) async throws -> [String: [Programme]] {
        try await authed { ep, tok in
            let js = try await self.request(ep, tok, [("type", "itv"), ("action", "get_epg_info"), ("period", String(periodHours))],
                                            maxBytes: 40 << 20)
            guard let data = (js as? JSONObject)?["data"] as? JSONObject else { return [:] }
            var out: [String: [Programme]] = [:]
            for (id, list) in data {
                out[id] = ((list as? [Any]) ?? []).compactMap { item -> Programme? in
                    guard let o = item as? JSONObject, let start = o.int64("start_timestamp"),
                          let stop = o.int64("stop_timestamp"), let title = o.string("name") else { return nil }
                    return Programme(start: start, stop: stop, title: title, description: o.string("descr"))
                }
            }
            return out
        }
    }

    /// Subscription details. Portals put the expiry date under different names.
    public func accountInfo() async throws -> AccountInfo {
        try await authed { ep, tok in
            guard let obj = try await self.request(ep, tok, [("type", "account_info"), ("action", "get_main_info")]) as? JSONObject else {
                return AccountInfo(expiry: nil, plan: nil)
            }
            let expiry = ["end_date", "exp_date", "expire_billing_date", "tariff_expired_date", "phone"].lazy
                .compactMap { obj.string($0) }
                .first { $0 != "0" && $0.contains(where: \.isNumber) }
            return AccountInfo(expiry: expiry, plan: obj.string("tariff_plan") ?? obj.string("tariff"))
        }
    }

    /// Keep-alive the portal expects every `timeslot` seconds while the app is in use.
    public func watchdog() async throws {
        _ = try await authed { ep, tok in
            try await self.request(ep, tok, [("type", "watchdog"), ("action", "get_events"), ("init", "0"),
                                             ("cur_play_type", "1"), ("event_active_id", "0")])
        }
    }

    // MARK: - Authentication

    private func authed<T>(_ block: (URL, String) async throws -> T) async throws -> T {
        if endpoint == nil || token == nil { _ = try await authenticate() }
        guard let ep = endpoint, let tok = token else { throw HindsError.authFailed("No session") }
        do {
            return try await block(ep, tok)
        } catch let e as HindsError where e.isAuthFailed {
            // Another call may already have renewed the token while this one waited.
            if token == nil || token == tok {
                if token == tok && Date().timeIntervalSince(lastAuthAt) < 60 { throw e }
                _ = try await authenticate()
            }
            guard let ep2 = endpoint, let tok2 = token else { throw e }
            return try await block(ep2, tok2)
        }
    }

    private func authenticate() async throws -> StalkerSession {
        if let running = authTask { return try await running.value }
        let task = Task { try await self.authenticateNow() }
        authTask = task
        defer { authTask = nil }
        return try await task.value
    }

    /// Tries the known endpoint first, then the discovery candidates.
    private func authenticateNow() async throws -> StalkerSession {
        var candidates = endpoint.map { [$0] } ?? []
        for c in try Self.candidateEndpoints(profile.portalURL) where !candidates.contains(c) { candidates.append(c) }
        var failure: Error?
        for candidate in candidates {
            let handshake: (token: String, random: String?)
            do {
                handshake = try await self.handshake(candidate)
            } catch let e as HindsError {
                switch e {
                case .notAPortal: failure = failure ?? e; continue
                case .throttled: failure = e; continue // may be a firewall rule on a wrong path: keep probing
                default: throw e // a real portal answered with a definitive error
                }
            } catch {
                failure = failure ?? error
                continue
            }
            endpoint = candidate
            token = handshake.token
            lastAuthAt = Date()
            let s = try await getProfile(candidate, handshake.token, handshake.random)
            stalkerSession = s
            return s
        }
        token = nil
        throw failure ?? HindsError.notAPortal("No portal found")
    }

    private func handshake(_ ep: URL) async throws -> (token: String, random: String?) {
        let js = try await request(ep, nil, [("type", "stb"), ("action", "handshake"), ("token", ""), ("prehash", "0")], probe: true)
        guard let obj = js as? JSONObject else { throw HindsError.badResponse("Unexpected handshake response") }
        guard let tok = obj.string("token") else { throw HindsError.authFailed("Portal did not issue a token") }
        return (tok, obj.string("random"))
    }

    private func getProfile(_ ep: URL, _ tok: String, _ random: String?) async throws -> StalkerSession {
        let metricsObject: [String: String] = [
            "mac": profile.mac, "sn": profile.serialNumber, "model": profile.stbType, "type": "STB",
            "uid": profile.deviceID, "random": random ?? "",
        ]
        let metricsData = try JSONSerialization.data(withJSONObject: metricsObject, options: [.sortedKeys])
        let js = try await request(ep, tok, [
            ("type", "stb"), ("action", "get_profile"), ("hd", "1"), ("ver", Self.verString), ("num_banks", "2"),
            ("sn", profile.serialNumber), ("stb_type", profile.stbType), ("client_type", "STB"), ("image_version", "218"),
            ("video_out", "hdmi"), ("device_id", profile.deviceID), ("device_id2", profile.deviceID2),
            ("signature", profile.signature), ("auth_second_step", "1"), ("hw_version", "1.7-BD-00"),
            ("not_valid_token", "0"), ("metrics", String(decoding: metricsData, as: UTF8.self)),
            ("timestamp", String(Int(Date().timeIntervalSince1970))), ("api_signature", "262"),
        ])
        guard let obj = js as? JSONObject else {
            throw HindsError.blocked("The portal returned no profile. Is this MAC address registered with your provider?")
        }
        let message = obj.string("block_msg") ?? obj.string("msg")
        switch obj.int("status") ?? 0 {
        case 0: break
        case 2: throw HindsError.blocked(message ?? "This portal needs a username and password, which isn't supported yet.")
        case let status: throw HindsError.blocked(message ?? "The portal rejected this device (status \(status)).")
        }
        return StalkerSession(endpoint: ep.absoluteString,
                              timeslotSeconds: min(max(obj.int("timeslot") ?? 90, 30), 600),
                              watchdogTimeoutSeconds: obj.int("watchdog_timeout") ?? 120)
    }

    // MARK: - Transport

    private struct Items: @unchecked Sendable { let page: Int; let value: [JSONObject] }

    nonisolated private func orderedListAllPages(_ ep: URL, _ tok: String, type: String) async throws -> [JSONObject] {
        let pageParams: @Sendable (Int) -> [(String, String)] = { p in
            [("type", type), ("action", "get_ordered_list"), ("genre", "*"), ("fav", "0"), ("sortby", "number"), ("p", String(p))]
        }
        guard let first = try await request(ep, tok, pageParams(1)) as? JSONObject else { return [] }
        let total = first.int("total_items") ?? 0
        let perPage = max(first.int("max_page_items") ?? 14, 1)
        let pages = min((total + perPage - 1) / perPage, 2000)
        var byPage: [Int: [JSONObject]] = [1: itemArray(first)]
        if pages >= 2 {
            try await withThrowingTaskGroup(of: Items.self) { group in
                var next = 2
                while next <= pages && next < 6 { // four pages at a time
                    let p = next
                    group.addTask { Items(page: p, value: itemArray(try await self.request(ep, tok, pageParams(p)))) }
                    next += 1
                }
                while let result = try await group.next() {
                    byPage[result.page] = result.value
                    if next <= pages {
                        let p = next
                        group.addTask { Items(page: p, value: itemArray(try await self.request(ep, tok, pageParams(p)))) }
                        next += 1
                    }
                }
            }
        }
        return byPage.keys.sorted().flatMap { byPage[$0] ?? [] }
    }

    nonisolated private func request(_ ep: URL, _ tok: String?, _ params: [(String, String)], probe: Bool = false,
                                     maxBytes: Int = 48 << 20) async throws -> Any {
        guard var comps = URLComponents(url: ep, resolvingAgainstBaseURL: false) else { throw HindsError.notAPortal("Bad URL") }
        comps.percentEncodedQuery = Self.query(params + [("JsHttpRequest", "1-xml")])
        guard let url = comps.url else { throw HindsError.notAPortal("Bad URL") }
        var req = URLRequest(url: url)
        req.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("Model: \(profile.stbType); Link: Ethernet", forHTTPHeaderField: "X-User-Agent")
        req.setValue(Self.referer(for: ep), forHTTPHeaderField: "Referer")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("mac=\(Self.encode(profile.mac)); stb_lang=en; timezone=\(Self.encode(profile.timezone))", forHTTPHeaderField: "Cookie")
        if let tok { req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization") }
        let call = "\(params.first { $0.0 == "type" }?.1 ?? "")/\(params.first { $0.0 == "action" }?.1 ?? "")"
        let result: (Data, URLResponse)
        do {
            result = try await (probe ? probeSession : session).data(for: req)
        } catch {
            if call != "watchdog/get_events" { Diagnostics.shared.add("portal", "\(call) failed: \(error.localizedDescription)") }
            throw error
        }
        return try Self.parseResponse(data: result.0, status: (result.1 as? HTTPURLResponse)?.statusCode ?? 200,
                                      path: ep.path, hasToken: tok != nil, maxBytes: maxBytes, call: call)
    }

    static func parseResponse(data: Data, status: Int, path: String, hasToken: Bool, maxBytes: Int, call: String) throws -> Any {
        if data.count > maxBytes { throw HindsError.badResponse("Portal response too large") }
        let body = String(decoding: data, as: UTF8.self)
        if call != "watchdog/get_events" {
            // Big lists by size only; the short answers (links, profile) are what explain failures.
            let detail = listCalls.contains(call) ? "\(data.count) bytes" : String(body.prefix(200)).replacingOccurrences(of: "\n", with: " ")
            Diagnostics.shared.add("portal", "\(call) → HTTP \(status): \(detail)")
        }
        switch status {
        case 200...299: break
        case 401: throw HindsError.authFailed("HTTP 401")
        case 403, 429, 458, 509: throw HindsError.throttled(status)
        case 400, 404, 405, 410: throw HindsError.notAPortal("HTTP \(status) at \(path)")
        default: throw HindsError.serverError(status)
        }
        let trimmed = body.drop { $0.isWhitespace }
        if trimmed.lowercased().hasPrefix("authorization failed") { throw HindsError.authFailed("Authorization failed") }
        if trimmed.isEmpty || trimmed.hasPrefix("<") { throw HindsError.notAPortal("Not a portal API response at \(path)") }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed])
        } catch {
            throw HindsError.badResponse("Unreadable portal response")
        }
        guard let rootObject = root as? JSONObject, let js = rootObject["js"] else {
            throw HindsError.badResponse("Portal response has no 'js' field")
        }
        if hasToken, let n = js as? NSNumber, isJSONBool(n), !n.boolValue { throw HindsError.authFailed("Authorization failed") }
        // An error's explanation sits beside "js": {"js":{"error":…},"text":"Connection timeout…"}.
        if var obj = js as? JSONObject, obj["error"] != nil, obj["text"] == nil, let text = rootObject["text"] as? String {
            obj["text"] = text
            return obj
        }
        return js
    }

    private static let listCalls: Set<String> = [
        "itv/get_all_channels", "itv/get_ordered_list", "itv/get_epg_info", "itv/get_genres",
        "vod/get_ordered_list", "vod/get_categories", "radio/get_ordered_list",
    ]

    private static let verString =
        "ImageDescription: 0.2.18-r23-250; ImageDate: Wed Aug 29 10:49:53 EEST 2018; PORTAL version: 5.6.1; "
        + "API Version: JS API version: 343; STB API version: 146; Player Engine version: 0x58c"

    // MARK: - Pure helpers (tested)

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func query(_ params: [(String, String)]) -> String {
        params.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&")
    }

    /// API endpoints to probe, most likely first. Accepts what providers hand out:
    /// `http://host/c/`, `http://host/stalker_portal/c/`, `http://host:8080/`, `…/portal.php`.
    public static func candidateEndpoints(_ portalURL: String) throws -> [URL] {
        var s = portalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "http://" + s }
        guard var comps = URLComponents(string: s), let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = comps.host, !host.isEmpty else {
            throw HindsError.notAPortal("Invalid portal URL")
        }
        comps.query = nil
        comps.fragment = nil
        let path = comps.percentEncodedPath
        if path.hasSuffix(".php"), let url = comps.url { return [url] }
        var dir = path.hasSuffix("/") ? path : path + "/"
        let wasUIPath = dir.hasSuffix("/c/")
        if wasUIPath { dir.removeLast(2) }
        func at(_ p: String) -> URL? {
            var c = comps
            c.percentEncodedPath = dir + p
            return c.url
        }
        var list = (wasUIPath ? [at("server/load.php"), at("portal.php")] : [at("portal.php"), at("server/load.php")]).compactMap { $0 }
        if !dir.contains("/stalker_portal/"), let sp = at("stalker_portal/server/load.php") { list.append(sp) }
        var out: [URL] = []
        for u in list where !out.contains(u) { out.append(u) }
        return out
    }

    /// The portal's web UI directory, which real MAG boxes send as Referer.
    public static func referer(for ep: URL) -> String {
        guard var c = URLComponents(url: ep, resolvingAgainstBaseURL: false) else { return ep.absoluteString }
        let path = c.percentEncodedPath
        var dir = String(path[..<(path.lastIndex(of: "/") ?? path.startIndex)]) + "/"
        if dir.hasSuffix("server/") { dir.removeLast("server/".count) }
        c.percentEncodedPath = dir + "c/"
        c.query = nil
        return c.url?.absoluteString ?? ep.absoluteString
    }

    /// Strips player prefixes such as `ffmpeg `, `ffrt2 `, `auto ` from a portal `cmd`.
    public static func cleanStreamURL(_ cmd: String) -> String? {
        let t = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = t
        if let space = t.firstIndex(of: " "), space > t.startIndex, !t[..<space].contains("://") {
            candidate = t[t.index(after: space)...].trimmingCharacters(in: .whitespaces)
        }
        guard let range = candidate.range(of: "://") else { return nil }
        let scheme = candidate[..<range.lowerBound].lowercased()
        return ["http", "https", "rtmp", "rtsp", "udp", "rtp"].contains(scheme) ? candidate : nil
    }

    /// Some portals return links on `localhost`; they mean "the portal host".
    public static func rewriteLocalhost(_ url: String, _ ep: URL) -> String {
        guard var c = URLComponents(string: url), c.host == "localhost" || c.host == "127.0.0.1" else { return url }
        c.scheme = ep.scheme
        c.host = ep.host
        c.port = ep.port
        return c.url?.absoluteString ?? url
    }

    static func posterURL(_ path: String, _ ep: URL) -> String? {
        if path.hasPrefix("http://") || path.hasPrefix("https://") { return path }
        if path.hasPrefix("/") { return URL(string: path, relativeTo: ep)?.absoluteString }
        return nil
    }

    static func logoURL(_ logo: String, _ ep: URL) -> String? {
        if logo.hasPrefix("http://") || logo.hasPrefix("https://") { return logo }
        if logo.hasPrefix("/") { return URL(string: logo, relativeTo: ep)?.absoluteString }
        let root = referer(for: ep).dropLast(2) // "…/c/" → "…/"
        return "\(root)misc/logos/320/\(logo)"
    }

    static func parseChannel(_ o: JSONObject, _ ep: URL) -> Channel? {
        guard let id = o.string("id") else { return nil }
        guard let cmd = o.string("cmd") ?? ((o["cmds"] as? [Any])?.first as? JSONObject)?.string("url") else { return nil }
        return Channel(id: id, name: o.string("name") ?? "Channel \(id)", number: o.int("number") ?? 0,
                       groupID: o.string("tv_genre_id") ?? "", logo: o.string("logo").flatMap { logoURL($0, ep) },
                       stream: cmd, epgID: o.string("xmltv_id"))
    }

    static func parseVideo(_ o: JSONObject, _ categoryID: String, _ ep: URL) -> VideoItem? {
        guard let id = o.string("id"), let cmd = o.string("cmd") else { return nil }
        let year = o.string("year").flatMap { $0 == "0" || $0.lowercased() == "n/a" ? nil : $0 }
        return VideoItem(id: id, categoryID: o.string("category_id") ?? categoryID,
                         title: o.string("name") ?? o.string("o_name") ?? "Video \(id)",
                         description: o.string("description"),
                         poster: o.string("screenshot_uri").flatMap { posterURL($0, ep) },
                         year: year, durationMinutes: o.int("time") ?? 0, genres: o.string("genres_str"),
                         stream: cmd, episodeNumbers: o.intArray("series"), isSeries: o.flag("is_series"))
    }
}
