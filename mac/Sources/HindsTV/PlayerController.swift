import AVFoundation
import Combine
import Foundation
import HindsCore

/// The one player. Live TV, videos and radio share it: whoever plays sets `owner`, and playing
/// anything stops what was playing first, because providers allow one stream per account.
///
/// Provider TS streams go through `TSRelay` + `LocalHLSServer` (AVPlayer only plays TS inside
/// HLS); HLS, MP4 and audio streams go to AVPlayer directly.
@MainActor
final class PlayerController: ObservableObject {
    enum Owner { case live, video, radio }

    enum Status: Equatable {
        case idle
        case tuning
        case playing
        case failed(String)
    }

    let player = AVPlayer()
    @Published private(set) var status: Status = .idle
    @Published private(set) var owner: Owner?
    @Published private(set) var title = ""
    @Published private(set) var tunedIn: Double?
    @Published private(set) var isPaused = false

    private let server = LocalHLSServer()
    private var relay: TSRelay?
    private var task: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var itemObservers: Set<AnyCancellable> = []
    private var timeObserver: Any?
    private var startedAt = Date()

    /// Called every 10 s while a video plays, and on stop, with (position, duration).
    var onProgress: ((Double, Double) -> Void)?

    init() {
        player.automaticallyWaitsToMinimizeStalling = true
        player.publisher(for: \.timeControlStatus)
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.isPaused = state == .paused
                if state == .playing, self.status == .tuning {
                    self.status = .playing
                    self.tunedIn = Date().timeIntervalSince(self.startedAt)
                }
            }
            .store(in: &itemObservers)
    }

    /// Stops whatever plays, then resolves and plays a new stream. `startAt` seeks a video.
    func play(owner: Owner, title: String, userAgent: String, startAt: Double? = nil,
              resolve: @escaping () async throws -> [URL]) {
        stop()
        self.owner = owner
        self.title = title
        status = .tuning
        tunedIn = nil
        startedAt = Date()
        task = Task { [weak self] in
            do {
                let urls = try await resolve()
                var lastError: Error = HindsError.stream("Nothing to play.")
                for url in urls {
                    guard let self, !Task.isCancelled else { return }
                    do {
                        try await self.start(url, owner: owner, userAgent: userAgent, startAt: startAt)
                        return
                    } catch is CancellationError {
                        return
                    } catch {
                        lastError = error
                        self.teardown()
                    }
                }
                throw lastError
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                Diagnostics.shared.add("player", "failed: \(error.localizedDescription)")
                self.status = .failed(ErrorText.describe(error))
            }
        }
    }

    private func start(_ url: URL, owner: Owner, userAgent: String, startAt: Double?) async throws {
        Diagnostics.shared.add("player", "play \(url.absoluteString)")
        let item: AVPlayerItem
        if Self.needsRelay(url, owner: owner) {
            if let unsupported = Self.unsupportedFormat(url) { throw HindsError.stream(unsupported) }
            let relay = TSRelay(source: url, userAgent: userAgent)
            self.relay = relay
            server.setRelay(relay)
            relay.start()
            _ = try await server.start()
            try await relay.waitUntilReady()
            try Task.checkCancellation()
            item = AVPlayerItem(url: server.url(for: relay))
            item.preferredForwardBufferDuration = 4
        } else {
            if let unsupported = Self.unsupportedFormat(url) { throw HindsError.stream(unsupported) }
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": userAgent]])
            item = AVPlayerItem(asset: asset)
        }
        try Task.checkCancellation()
        player.replaceCurrentItem(with: item)
        if let startAt, startAt > 0 { _ = await player.seek(to: CMTime(seconds: startAt, preferredTimescale: 600)) }
        player.play()
        try await waitForPlayback(item)
        observe(item)
    }

    /// Waits until the item is ready (or fails), so a failure can move on to the next address.
    private func waitForPlayback(_ item: AVPlayerItem) async throws {
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            try Task.checkCancellation()
            if let error = relay?.error { throw error }
            switch item.status {
            case .readyToPlay: return
            case .failed: throw HindsError.stream(Self.describe(item.error))
            default: try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        throw HindsError.stream("The stream took too long to start.")
    }

    private func observe(_ item: AVPlayerItem) {
        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self?.status = .failed(Self.describe(error))
            }
            .store(in: &itemObservers)
        // A relay that gives up (stream ended, provider refused) explains itself better than AVPlayer.
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if let error = self.relay?.error, self.status != .failed(ErrorText.describe(error)) {
                    self.status = .failed(ErrorText.describe(error))
                    self.player.pause()
                }
            }
        }
        if owner == .video {
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 10, preferredTimescale: 1), queue: .main) {
                [weak self] _ in
                Task { @MainActor in self?.reportProgress() }
            }
        }
    }

    private func reportProgress() {
        guard let item = player.currentItem else { return }
        let position = item.currentTime().seconds
        let duration = item.duration.seconds
        if position.isFinite, duration.isFinite, duration > 0 { onProgress?(position, duration) }
    }

    func togglePause() {
        guard player.currentItem != nil else { return }
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }

    func seek(by seconds: Double) {
        guard owner == .video, let item = player.currentItem else { return }
        let target = max(item.currentTime().seconds + seconds, 0)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    /// Stops playback and frees the provider connection.
    func stop() {
        if owner == .video { reportProgress() }
        task?.cancel()
        task = nil
        teardown()
        owner = nil
        status = .idle
    }

    private func teardown() {
        watch?.cancel()
        watch = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        relay?.stop()
        relay = nil
        server.setRelay(nil)
    }

    // MARK: - Formats

    private static let directExtensions: Set<String> = ["m3u8", "mp4", "m4v", "mov", "mp3", "aac", "m4a", "wav"]

    /// TS (and anything that isn't a format AVPlayer opens itself) goes through the relay.
    static func needsRelay(_ url: URL, owner: Owner) -> Bool {
        if owner == .radio { return false }
        let ext = url.pathExtension.lowercased()
        if directExtensions.contains(ext) { return false }
        let query = url.query?.lowercased() ?? ""
        if query.contains("extension=m3u8") || query.contains(".m3u8") { return false }
        if owner == .video && (query.contains(".mp4") || query.contains("extension=mp4")) { return false }
        return true
    }

    static func unsupportedFormat(_ url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "mkv", "avi", "wmv", "flv", "webm":
            return "This video is \(url.pathExtension.uppercased()), which the Mac's own player can't play yet."
        default: return nil
        }
    }

    static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "Playback failed." }
        if error.domain == AVFoundationErrorDomain {
            switch error.code {
            case AVError.Code.fileFormatNotRecognized.rawValue, AVError.Code.decoderNotFound.rawValue:
                return "This channel uses a format the Mac's player can't play (often MP2 audio)."
            default: break
            }
        }
        return ErrorText.describe(error)
    }
}
