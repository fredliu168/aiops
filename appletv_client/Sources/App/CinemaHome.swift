import SwiftUI

enum Shelf: Hashable {
    case all, resume, added, recent, favorites, later, genre(String)

    var label: String {
        switch self {
        case .all: return "全部影片"
        case .resume: return "继续观看"
        case .added: return "最近添加"
        case .recent: return "最近观看"
        case .favorites: return "我的收藏"
        case .later: return "稍后观看"
        case .genre(let value): return value
        }
    }
}

struct CinemaHome: View {
    let settings: () -> Void
    let profiles: () -> Void
    let play: (PlaybackChoice) -> Void
    @EnvironmentObject private var library: Library
    @State private var shelf: Shelf = .all
    @State private var highlighted: String?
    @FocusState private var focusedID: String?

    private var shelves: [Shelf] {
        let resume: [Shelf] = library.history.isEmpty ? [] : [.resume]
        return [.all] + resume + [.favorites, .later, .added, .recent] + library.genres.map(Shelf.genre)
    }

    private var visible: [TVMovie] {
        switch shelf {
        case .all: return library.movies
        case .resume:
            return library.movies.compactMap { item in
                library.position(item).map { (item, $0.updated) }
            }.sorted { $0.1 > $1.1 }.map { $0.0 }
        case .favorites: return library.lists.movies(.favorites, in: library.movies)
        case .later: return library.lists.movies(.later, in: library.movies)
        case .recent: return library.lists.movies(.watched, in: library.movies)
        case .added:
            return Array(library.movies.sorted { ($0.addedAt ?? .distantPast) > ($1.addedAt ?? .distantPast) }.prefix(50))
        case .genre(let category):
            return library.movies.filter { $0.categories.contains(category) }
        }
    }

    var body: some View {
        let items = visible
        let selected = items.first { $0.id == highlighted } ?? items.first
        ZStack(alignment: .top) {
            Color.cinemaBase
            if let selected, let store = library.art {
                HeroArt(movie: selected, store: store)
            } else if library.movies.isEmpty {
                OrbitSky().opacity(0.55)
            }
            VStack(alignment: .leading, spacing: 0) {
                toolbar
                if library.movies.isEmpty {
                    empty
                } else {
                    Group {
                        if let selected {
                            hero(selected)
                        } else {
                            VStack(alignment: .leading, spacing: 14) {
                                Text(shelf.label).font(.title.bold())
                                Text(shelf == .favorites || shelf == .later ? "在影片详情页添加影片，即可在这里查看。" : "还没有观看记录")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 90)
                    .frame(height: 375, alignment: .center)
                    filters
                    ScrollView(.vertical) {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 32), count: 6),
                                  alignment: .leading, spacing: 34) {
                            ForEach(items) { movie in
                                let position = library.position(movie)
                                NavigationLink(value: movie) {
                                    Cover(movie: movie, store: library.art, position: position)
                                }
                                .buttonStyle(PosterStyle())
                                .focused($focusedID, equals: movie.id)
                                .accessibilityLabel(movie.title + "，" + movie.categories.joined(separator: "、"))
                            }
                        }
                        .padding(.horizontal, 90).padding(.top, 26).padding(.bottom, 78)
                    }
                    .id(shelf)
                    .focusSection()
                }
            }
        }
        .ignoresSafeArea()
        .onPlayPauseCommand {
            if let selected {
                play(PlaybackChoice(movie: selected, start: library.position(selected)?.time ?? 0))
            }
        }
        .onChange(of: items.first?.id, initial: true) { _, first in
            if let first, highlighted == nil {
                highlighted = first
                focusedID = first
            }
        }
        .onChange(of: focusedID) { _, id in if let id { highlighted = id } }
        .onChange(of: shelves) { _, new in if !new.contains(shelf) { shelf = .all } }
    }

    private var toolbar: some View {
        HStack(spacing: 24) {
            Brand()
            if !library.movies.isEmpty {
                Text("\(library.movies.count) 部").font(.system(size: 25)).foregroundStyle(.white.opacity(0.65))
            }
            Spacer()
            if library.loading || library.caching {
                ProgressView().controlSize(.small)
                Text(library.status).font(.system(size: 25))
            } else if !library.warning.isEmpty && !library.movies.isEmpty {
                Text(library.warning).lineLimit(2).font(.system(size: 24)).foregroundStyle(Color.cinemaGold)
            } else if let error = library.cinema.error, !error.isEmpty {
                Text("观影同步暂不可用").font(.system(size: 23)).foregroundStyle(Color.cinemaGold)
                    .lineLimit(1)
            }
            if let profile = library.cinema.activeProfile {
                Button(action: profiles) {
                    Label(profile.name, systemImage: "person.crop.circle")
                }
                .buttonStyle(FilterStyle(selected: false))
                .accessibilityLabel("切换观影档案：\(profile.name)")
            }
            NavigationLink(value: LibraryPage.search) {
                Image(systemName: "magnifyingglass").accessibilityLabel("搜索片库")
            }
            Button(action: library.refresh) {
                Image(systemName: "arrow.clockwise").accessibilityLabel("重新扫描")
            }.disabled(library.loading)
            Button(action: settings) {
                Image(systemName: "gearshape.fill").accessibilityLabel("影片库设置")
            }
        }
        .buttonStyle(ToolbarStyle())
        .frame(height: 66)
        .padding(.horizontal, 90).padding(.top, 53)
        .focusSection()
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 28) {
            Text(library.loading ? "正在整理影片库" : library.warning.isEmpty ? "没有找到影片" : "无法读取影片库")
                .font(.system(size: 65, weight: .bold))
            if !library.loading {
                Text(library.warning.isEmpty
                    ? "在所选目录或其子目录中添加 MP4、MOV、M4V 或 MKV 影片，然后重新扫描。"
                    : library.warning)
                    .font(.system(size: 31)).foregroundStyle(.secondary).frame(maxWidth: 940, alignment: .leading)
                HStack(spacing: 30) {
                    Button("重新扫描", action: library.refresh).buttonStyle(CinemaButton(prominent: true))
                    Button("连接设置", action: settings).buttonStyle(CinemaButton())
                }
                .padding(.top, 13)
            }
        }.padding(.leading, 90).frame(maxHeight: .infinity)
    }

    private func hero(_ movie: TVMovie) -> some View {
        let position = library.position(movie)
        let year = movie.year.map { [String($0)] } ?? []
        let score = movie.score.map { [$0] } ?? []
        let info = (score + year + movie.categories.prefix(3) + [movie.container.uppercased()]).joined(separator: "   ·   ")
        return VStack(alignment: .leading, spacing: 14) {
            Text(info).font(.system(size: 26, weight: .semibold)).foregroundStyle(Color.cinemaGold)
            Text(movie.title).lineLimit(1).minimumScaleFactor(0.56).font(.system(size: 72, weight: .bold))
            Text(movie.overview.isEmpty ? movie.path : movie.overview)
                .lineLimit(2, reservesSpace: true)
                .font(.system(size: 28)).foregroundStyle(.white.opacity(0.76))
                .frame(width: 930, alignment: .leading)
            HStack(spacing: 30) {
                Button { play(PlaybackChoice(movie: movie, start: position?.time ?? 0)) } label: {
                    Label(position == nil ? "播放" : "继续播放", systemImage: "play.fill")
                }
                .buttonStyle(CinemaButton(prominent: true))
                if position != nil {
                    Button("从头播放") { play(PlaybackChoice(movie: movie, start: 0)) }.buttonStyle(CinemaButton())
                }
                NavigationLink(value: movie) {
                    Label("详情", systemImage: "info.circle")
                }
                .buttonStyle(CinemaButton())
            }
            .padding(.top, 12)
        }
        .frame(width: 1040, alignment: .leading)
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 16) {
                ForEach(shelves, id: \.self) { filter in
                    if filter == .added {
                        ForEach([LibraryGroup.Kind.series, .collection], id: \.self) { kind in
                            NavigationLink(value: LibraryPage.index(kind)) {
                                Label(kind.rawValue, systemImage: kind == .series ? "tv" : "square.stack")
                            }.buttonStyle(FilterStyle(selected: false))
                        }
                    }
                    Button(filter.label) {
                        if filter != shelf {
                            shelf = filter
                            highlighted = visible.first?.id
                        }
                    }
                    .buttonStyle(FilterStyle(selected: filter == shelf))
                }
            }
            .padding(.horizontal, 90).padding(.vertical, 14)
        }.scrollIndicators(.hidden).focusSection()
    }
}

struct HeroArt: View {
    let movie: TVMovie
    let store: ArtworkStore
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { proxy in
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: proxy.size.width * 0.72, height: proxy.size.height, alignment: .center)
                    .clipped().frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .frame(height: 680)
        .overlay(LinearGradient(stops: [
            .init(color: .cinemaBase, location: 0.295),
            .init(color: .cinemaBase.opacity(0.65), location: 0.49),
            .init(color: .cinemaBase.opacity(0.08), location: 0.80)
        ], startPoint: .leading, endPoint: .trailing))
        .overlay(LinearGradient(stops: [
            .init(color: .cinemaBase.opacity(0.52), location: 0),
            .init(color: .clear, location: 0.35),
            .init(color: .cinemaBase, location: 0.95)
        ], startPoint: .top, endPoint: .bottom))
        .task(id: ArtworkStore.Request(movie: movie, source: ObjectIdentifier(store))) {
            try? await Task.sleep(for: .milliseconds(170))
            guard !Task.isCancelled else { return }
            var next = await store.image(for: movie, wide: true)
            if next == nil { next = await store.image(for: movie, wide: false) }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) { image = next }
        }
    }
}

struct Cover: View {
    let movie: TVMovie
    let store: ArtworkStore?
    let position: Position?
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Color.white.opacity(0.09)
                .aspectRatio(0.72, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        VStack(spacing: 20) {
                            Image(systemName: "film").font(.system(size: 54))
                            Text(movie.title).font(.system(size: 25)).lineLimit(3).multilineTextAlignment(.center)
                        }.padding().foregroundStyle(.secondary)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let position {
                        ProgressView(value: position.time / position.duration)
                            .tint(Color.cinemaGold).padding(14).background(.black.opacity(0.54))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
            Text(movie.title).lineLimit(1).font(.system(size: 26, weight: .medium))
        }
        .task(id: ArtworkStore.Request(movie: movie, source: store.map(ObjectIdentifier.init))) {
            let next = await store?.image(for: movie, wide: false)
            if !Task.isCancelled { image = next }
        }
    }
}

struct PosterStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(focused ? Color.white : .white.opacity(0.82))
            .background(alignment: .top) {
                RoundedRectangle(cornerRadius: 16).stroke(.white, lineWidth: focused ? 8 : 0)
                    .aspectRatio(0.72, contentMode: .fit)
            }
            .scaleEffect(configuration.isPressed ? 0.98 : focused ? 1.07 : 1)
            .animation(.easeOut(duration: 0.16), value: focused)
    }
}

private struct ToolbarStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 28, weight: .semibold)).frame(width: 62, height: 62)
            .foregroundStyle(focused ? Color.black : Color.white)
            .background(focused ? Color.white : .white.opacity(0.17), in: Circle())
            .scaleEffect(focused ? 1.1 : 1)
    }
}

struct FilterStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 27, weight: .medium))
            .foregroundStyle(focused ? Color.black : selected ? .cinemaGold : Color.white.opacity(0.76))
            .padding(.horizontal, 30).frame(height: 58)
            .background(focused ? .white : selected ? Color.cinemaGold.opacity(0.16) : Color.white.opacity(0.07), in: Capsule())
    }
}
