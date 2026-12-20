import SwiftUI

enum LibraryPage: Hashable {
    case search
    case index(LibraryGroup.Kind)
    case group(LibraryGroup.Key)
}

struct LibraryBrowser: View {
    let page: LibraryPage
    @EnvironmentObject private var library: Library
    @State private var query = ""
    @State private var season: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            switch page {
            case .search:
                Text("搜索片库").font(.title.bold())
                TextField("片名、演员、导演、年份或类型", text: $query)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .padding(.trailing, 36)
                let hits = query.isEmpty ? library.movies : library.movies.filter { $0.matches(query) }
                Text("\(hits.count) 个结果").foregroundStyle(Color.cinemaGold)
                grid(hits, empty: "没有找到匹配的影片，试试其他关键词。")
            case .index(let kind):
                let groups = LibraryGroup.groups(kind, in: library.movies)
                Text(kind.rawValue).font(.title.bold())
                Text("共 \(groups.count) 个").foregroundStyle(Color.cinemaGold)
                if groups.isEmpty {
                    Text(kind == .series ? "没有找到剧集。可在文件名中标注 S01E01。" : "没有找到系列电影。可在 NFO 中添加合集名称。")
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 38) {
                        ForEach(groups) { group in
                            if let cover = group.items.first {
                                NavigationLink(value: LibraryPage.group(group.id)) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Cover(movie: named(cover, group.id.name), store: library.art, position: nil)
                                        Text(kind == .series ? "\(group.seasons.count) 季 · \(group.items.count) 集" : "\(group.items.count) 部")
                                            .font(.caption).foregroundStyle(Color.cinemaGold)
                                    }
                                }.buttonStyle(PosterStyle())
                            }
                        }
                    }.padding(.vertical, 28).padding(.horizontal, 20)
                }.focusSection()
            case .group(let key):
                Text(key.name).font(.title.bold()).lineLimit(1).minimumScaleFactor(0.6)
                if let group = LibraryGroup.groups(key.kind, in: library.movies).first(where: { $0.id == key }) {
                    let seasons = group.seasons
                    let active = season.flatMap { seasons.contains($0) ? $0 : nil } ?? seasons.first
                    if key.kind == .series {
                        ScrollView(.horizontal) {
                            HStack(spacing: 20) {
                                ForEach(seasons, id: \.self) { number in
                                    Button(number == 0 ? "特别篇" : "第 \(number) 季") { season = number }
                                        .buttonStyle(FilterStyle(selected: active == number))
                                }
                            }.padding(.horizontal, 12).padding(.vertical, 18)
                        }.scrollIndicators(.hidden).focusSection()
                    }
                    let items = group.items.filter { key.kind == .collection || ($0.season ?? 1) == active }
                    grid(items, empty: "暂无可播放的影片").id(active)
                } else {
                    Text("片库已更新，请返回重新选择。")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 76).padding(.top, 68)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LinearGradient(colors: [Color(red: 0.10, green: 0.12, blue: 0.18), .cinemaBase],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .ignoresSafeArea()
    }

    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 36), count: 6) }

    private func named(_ movie: TVMovie, _ title: String) -> TVMovie {
        var cover = movie
        cover.title = title
        return cover
    }

    @ViewBuilder private func grid(_ movies: [TVMovie], empty: String) -> some View {
        if movies.isEmpty {
            Text(empty).foregroundStyle(.secondary).padding(.top, 70)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 38) {
                    ForEach(movies) { movie in
                        NavigationLink(value: movie) {
                            Cover(movie: movie, store: library.art, position: library.position(movie))
                                .overlay(alignment: .topLeading) {
                                    if let episode = movie.episode {
                                        Text("第 \(episode) 集").font(.caption.bold())
                                            .padding(10).background(.black.opacity(0.8), in: Capsule()).padding(12)
                                    }
                                }
                        }.buttonStyle(PosterStyle())
                    }
                }.padding(.vertical, 28).padding(.horizontal, 20)
            }.focusSection()
        }
    }
}
