import Foundation
import Network

/// Reads a provider's MPEG-TS stream and keeps it as live HLS segments (`TSSegmenter`) for
/// `LocalHLSServer` to hand to AVPlayer. One connection to the provider at a time; a stream that
/// drops is reopened a few times before giving up.
public final class TSRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public let id = UUID().uuidString.prefix(8).lowercased()
    private let source: URL
    private let userAgent: String
    private let lock = NSLock()
    private let segmenter = TSSegmenter()
    private var session: URLSession?
    private var stopped = false
    private var reconnects = 0
    private var bytesThisConnection = 0
    private var failure: Error?

    public init(source: URL, userAgent: String) {
        self.source = source
        self.userAgent = userAgent
        super.init()
    }

    public func start() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        connect()
    }

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        session?.invalidateAndCancel()
        session = nil
    }

    private func connect() {
        lock.lock()
        let isStopped = stopped
        bytesThisConnection = 0
        lock.unlock()
        guard !isStopped, let session else { return }
        var request = URLRequest(url: source)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        session.dataTask(with: request).resume()
    }

    // MARK: - What the server and player read

    public var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    public var segmentCount: Int {
        lock.lock(); defer { lock.unlock() }
        return segmenter.segments.count
    }

    public func playlist() -> String? {
        lock.lock(); defer { lock.unlock() }
        return segmenter.playlist()
    }

    public func segmentData(_ sequence: Int) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return segmenter.segment(sequence)?.data
    }

    /// Waits for the first `segments` segments (enough for AVPlayer to start), or the stream's error.
    public func waitUntilReady(segments: Int = 2, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let error { throw error }
            if segmentCount >= segments { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw HindsError.stream(segmentCount == 0 && bytesIn == 0
            ? "The stream didn't start. The channel may be off air, or another device is using this account."
            : "The stream arrived in a form Hinds TV couldn't read.")
    }

    private var bytesIn: Int {
        lock.lock(); defer { lock.unlock() }
        return segmenter.bytesIn
    }

    // MARK: - URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let code = http.statusCode
            Diagnostics.shared.add("player", "stream → HTTP \(code)")
            fail([403, 429, 458, 509].contains(code)
                ? HindsError.stream("The provider refused the stream (HTTP \(code)). Another device may be using this account.")
                : HindsError.stream("The stream failed to load (HTTP \(code))."))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        segmenter.feed(data)
        bytesThisConnection += data.count
        if bytesThisConnection > 2_000_000 { reconnects = 0 }
        lock.unlock()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let done = stopped || failure != nil
        let attempt = reconnects
        if !done { reconnects += 1 }
        lock.unlock()
        if done { return }
        if attempt >= 4 {
            fail(HindsError.stream(error == nil ? "The stream ended." : "Lost connection to the stream. Check your internet connection."))
            return
        }
        Diagnostics.shared.add("player", "stream dropped (\(error?.localizedDescription ?? "ended")); reconnecting")
        lock.lock()
        segmenter.markDiscontinuity()
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in self?.connect() }
    }

    private func fail(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }
}

/// A tiny HTTP server on 127.0.0.1 that serves the current relay as `/<relay id>/live.m3u8` and
/// `/<relay id>/seg<N>.ts`. Only reachable from this Mac.
public final class LocalHLSServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "hinds.hls-server")
    private let lock = NSLock()
    private var listener: NWListener?
    private var relay: TSRelay?
    public private(set) var port: UInt16 = 0

    public init() {}

    public func setRelay(_ relay: TSRelay?) {
        lock.lock()
        self.relay = relay
        lock.unlock()
    }

    public func url(for relay: TSRelay) -> URL {
        URL(string: "http://127.0.0.1:\(port)/\(relay.id)/live.m3u8")!
    }

    /// Starts listening (once) and returns the port.
    public func start() async throws -> UInt16 {
        if port != 0 { return port }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case let .failed(error):
                    if once.claim() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        self.port = port
        return port
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                self.respond(connection, requestLine: head.components(separatedBy: "\r\n").first ?? "")
            } else if error != nil || isComplete || buffer.count > 65_536 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, requestLine: String) {
        let parts = requestLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"
        let segments = path.split(separator: "/").map(String.init)
        lock.lock()
        let relay = self.relay
        lock.unlock()
        var status = "404 Not Found"
        var type = "text/plain"
        var body = Data()
        if let relay, segments.count == 2, segments[0] == relay.id {
            let name = segments[1]
            if name == "live.m3u8", let playlist = relay.playlist() {
                status = "200 OK"
                type = "application/vnd.apple.mpegurl"
                body = Data(playlist.utf8)
            } else if name.hasPrefix("seg"), name.hasSuffix(".ts"),
                      let n = Int(name.dropFirst(3).dropLast(3)), let data = relay.segmentData(n) {
                status = "200 OK"
                type = "video/mp2t"
                body = data
            }
        }
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
        var response = Data(head.utf8)
        if !requestLine.hasPrefix("HEAD") { response.append(body) }
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Resumes a continuation exactly once from callbacks that may fire repeatedly.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
