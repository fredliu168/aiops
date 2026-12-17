import Foundation
import SwiftUI

struct MovieDetailScreen: View {
    let movie: TVMovie
    let play: (PlaybackChoice) -> Void
    @EnvironmentObject private var library: Library
    @FocusState private var focus: FocusTarget?

    private enum FocusTarget: Hashable {
        case play
        case restart
    }

    var body: some View {
        let position = library.position(movie)
        let related = MovieRecommendations.related(to: movie, in: library.movies)
        ZStack(alignment: .top) {
            Color.cinemaBase
            if let store = library.art {
                HeroArt(movie: movie, store: store)
            } else {
                OrbitSky().opacity(0.35)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    Spacer().frame(height: 170)
                    Text(metadata.joined(separator: "   ·   "))
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(Color.cinemaGold)
                    Text(movie.title)
                        .font(.system(size: 72, weight: .bold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .frame(maxWidth: 1400, alignment: .leading)
                        .padding(.top, 14)
                    Text("简介")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(Color.cinemaGold)
                        .padding(.top, 34)
                    Text(movie.overview.isEmpty ? "暂无简介。" : movie.overview)
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineSpacing(6)
                        .frame(maxWidth: 1120, alignment: .leading)
                        .padding(.top, 12)
                    actions(position)
                    if !related.isEmpty {
                        relatedSection(related)
                    }
                }
                .padding(.horizontal, 90)
                .padding(.bottom, 80)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea()
        .defaultFocus($focus, .play)
    }

    private var metadata: [String] {
        var parts: [String] = []
        if let year = movie.year { parts.append(String(year)) }
        parts.append(movie.categories.joined(separator: "、"))
        parts.append(movie.container.uppercased())
        if movie.bytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: movie.bytes, countStyle: .file))
        }
        return parts
    }

    private func actions(_ position: Position?) -> some View {
        HStack(spacing: 30) {
            Button {
                play(PlaybackChoice(movie: movie, start: position?.time ?? 0))
            } label: {
                Label(position == nil ? "播放" : "继续播放", systemImage: "play.fill")
            }
            .buttonStyle(CinemaButton(prominent: true))
            .focused($focus, equals: .play)
            if position != nil {
                Button("从头播放") {
                    play(PlaybackChoice(movie: movie, start: 0))
                }
                .buttonStyle(CinemaButton())
                .focused($focus, equals: .restart)
            }
        }
        .padding(.top, 30)
        .focusSection()
    }

    private func relatedSection(_ movies: [TVMovie]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Text("更多同类型影片")
                    .font(.system(size: 38, weight: .bold))
                Text("选中即可播放")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(.top, 54)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 28) {
                    ForEach(movies) { item in
                        Button {
                            play(PlaybackChoice(movie: item,
                                                start: library.position(item)?.time ?? 0))
                        } label: {
                            Cover(movie: item, store: library.art, position: library.position(item))
                                .frame(width: 250)
                        }
                        .buttonStyle(PosterStyle())
                        .accessibilityLabel(item.title + "，" + item.categories.joined(separator: "、"))
                    }
                }
                .padding(.vertical, 26)
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .focusSection()
        }
    }
}
