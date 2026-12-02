import HindsCore
import SwiftUI

struct VideoGrid: View {
    @EnvironmentObject private var model: AppModel
    private let columns = [GridItem(.adaptive(minimum: 120, maximum: 160), spacing: 14)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(model.videos) { video in
                    PosterCard(video: video, selected: model.selectedVideo?.id == video.id)
                        .onTapGesture(count: 2) {
                            model.selectedVideo = video
                            if !video.hasEpisodes { model.playVideo(video) }
                        }
                        .onTapGesture { model.selectedVideo = video }
                        .onAppear { if video.id == model.videos.last?.id, model.videosHaveMore { model.loadMoreVideos() } }
                }
            }
            .padding(14)
            if model.loadingVideos { ProgressView().padding() }
        }
        .overlay {
            if model.videos.isEmpty && !model.loadingVideos, let error = model.videoError {
                Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            }
        }
        .searchable(text: $model.videoSearch, placement: .toolbar, prompt: "Search this category")
        .onChange(of: model.videoSearch) { _ in model.searchVideosSoon() }
        .toolbar {
            ToolbarItem {
                Picker("Sort", selection: $model.videoSortByName) {
                    Text("Newest").tag(false)
                    Text("A–Z").tag(true)
                }
                .pickerStyle(.segmented)
            }
        }
    }
}

struct PosterCard: View {
    @EnvironmentObject private var model: AppModel
    let video: VideoItem
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(url: video.poster, size: 120, symbol: video.hasEpisodes ? "rectangle.stack" : "film", aspect: 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.hindsGold : .clear, lineWidth: 3))
                .overlay(alignment: .bottom) {
                    if let resume = model.resumePosition(video), video.durationMinutes > 0 {
                        ProgressView(value: min(resume / Double(video.durationMinutes * 60), 1))
                            .tint(Color.hindsGold).padding(6)
                    }
                }
            Text(video.title).font(.callout).lineLimit(2)
            if let year = video.year { Text(year).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(width: 120)
        .contentShape(Rectangle())
    }
}

/// Details: Resume / Play from start, and episodes for a series.
struct VideoDetails: View {
    @EnvironmentObject private var model: AppModel
    let video: VideoItem

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 20) {
                    Artwork(url: video.poster, size: 180, symbol: "film", aspect: 1.5)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 10) {
                        Text(video.title).font(.largeTitle.bold())
                        Text(meta).foregroundStyle(.secondary)
                        if let description = video.description { Text(description).fixedSize(horizontal: false, vertical: true) }
                        if !video.hasEpisodes { buttons(nil) }
                    }
                }
                if video.hasEpisodes {
                    Text("Episodes").font(.title2.bold())
                    if model.loadingEpisodes { ProgressView() }
                    ForEach(model.episodes) { episode in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(episode.title)
                                if let season = episode.season { Text(season).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            buttons(episode)
                        }
                        .padding(.vertical, 4)
                        Divider()
                    }
                    if !model.loadingEpisodes && model.episodes.isEmpty { Text("No episodes found.").foregroundStyle(.secondary) }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func buttons(_ episode: Episode?) -> some View {
        HStack {
            if let resume = model.resumePosition(video, episode) {
                Button("Resume from \(Format.duration(resume))") { model.playVideo(video, episode: episode) }
                    .buttonStyle(.borderedProminent)
                Button("Play from start") { model.playVideo(video, episode: episode, fromStart: true) }
            } else {
                Button { model.playVideo(video, episode: episode) } label: { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var meta: String {
        var parts: [String] = []
        if let year = video.year { parts.append(year) }
        if video.durationMinutes > 0 { parts.append("\(video.durationMinutes) min") }
        if let genres = video.genres { parts.append(genres) }
        return parts.joined(separator: " · ")
    }
}
