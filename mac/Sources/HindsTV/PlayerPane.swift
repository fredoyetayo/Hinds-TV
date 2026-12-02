import AVKit
import HindsCore
import SwiftUI

/// AppKit's player view: native controls, picture in picture, full screen and AirPlay.
struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    let showsTimeline: Bool

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.allowsPictureInPicturePlayback = true
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        view.showsTimecodes = showsTimeline
    }
}

/// The video with what's on: channel banner (now/next), status while tuning, errors.
struct PlayerPane: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerController

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            PlayerSurface(player: player.player, showsTimeline: player.owner == .video)
            overlay
        }
        .overlay(alignment: .top) {
            if let toast = model.toast {
                Text(toast)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.75), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(.top, 16)
            }
        }
        .clipped()
    }

    @ViewBuilder private var overlay: some View {
        switch player.status {
        case .tuning:
            VStack(spacing: 12) {
                ProgressView().controlSize(.large).tint(.white)
                Text(player.title).font(.title3.weight(.semibold)).foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(message):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(Color.hindsLive)
                Text(message).multilineTextAlignment(.center).foregroundStyle(.white).frame(maxWidth: 440)
                Button("Try again") { retry() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .idle:
            if model.currentChannel == nil && model.currentStation == nil {
                VStack(spacing: 8) {
                    Image(systemName: "play.tv").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text(model.section == .vod ? "Pick something to watch." : "Pick a channel.").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .playing:
            if player.owner == .radio, let station = model.currentStation {
                VStack(spacing: 14) {
                    Artwork(url: station.logo, size: 120, symbol: "radio")
                    Text(station.name).font(.title2.bold()).foregroundStyle(.white)
                    Text("Playing").foregroundStyle(.white.opacity(0.7))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        if player.owner == .live || (player.status == .tuning && model.currentChannel != nil), let channel = model.currentChannel {
            ChannelBanner(channel: channel)
                .padding(16)
                .allowsHitTesting(false)
        }
    }

    private func retry() {
        if let channel = model.currentChannel {
            model.play(channel)
        } else if let station = model.currentStation {
            model.playStation(station)
        } else if let video = model.selectedVideo {
            model.playVideo(video)
        }
    }
}

struct ChannelBanner: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var player: PlayerController
    let channel: Channel

    var body: some View {
        let info = model.nowNext(channel)
        HStack(alignment: .top, spacing: 12) {
            Artwork(url: channel.logo, size: 44, symbol: "tv")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if channel.number > 0 { Text("\(channel.number)").foregroundStyle(Color.hindsGold).monospacedDigit() }
                    Text(channel.name).fontWeight(.semibold)
                    if model.favorites.contains(channel.id) { Image(systemName: "star.fill").foregroundStyle(Color.hindsGold) }
                    if let tuned = player.tunedIn {
                        Text(String(format: "Tuned in %.1f s", tuned)).font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                }
                if let now = info.now {
                    HStack(spacing: 6) {
                        Text("Now").font(.caption.bold()).foregroundStyle(Color.hindsLive)
                        Text(now.title).lineLimit(1)
                        Text(Format.time(now.start) + "–" + Format.time(now.stop)).font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                    ProgressView(value: Format.progress(now, at: model.now)).tint(Color.hindsGold).frame(maxWidth: 320)
                }
                if let next = info.next {
                    Text("Next  \(Format.time(next.start))  \(next.title)").font(.callout).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(14)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: 560, alignment: .leading)
    }
}

/// A channel logo, poster or station image, with a symbol while it loads or when there is none.
struct Artwork: View {
    let url: String?
    let size: CGFloat
    let symbol: String
    var aspect: CGFloat = 1

    var body: some View {
        Group {
            if let url, let parsed = URL(string: url) {
                AsyncImage(url: parsed) { phase in
                    if let image = phase.image {
                        image.resizable().aspectRatio(contentMode: .fit)
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size * aspect)
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            .overlay(Image(systemName: symbol).foregroundStyle(.secondary))
    }
}

enum Format {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static func time(_ epoch: Int64) -> String { timeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch))) }

    static func progress(_ p: Programme, at date: Date) -> Double {
        let span = Double(p.stop - p.start)
        guard span > 0 else { return 0 }
        return min(max((date.timeIntervalSince1970 - Double(p.start)) / span, 0), 1)
    }

    static func duration(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
