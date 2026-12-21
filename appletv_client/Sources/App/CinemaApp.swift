import SwiftUI

@main
struct CinemaApp: App {
    @StateObject private var library = Library()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            MainScreen()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .onAppear { library.start() }
                .onChange(of: phase) { _, phase in
                    if phase == .active { library.refreshIfNeeded() }
                }
        }
    }
}

struct MainScreen: View {
    @EnvironmentObject private var library: Library
    @State private var settings = false
    @State private var profilesOpen = false
    @State private var selection: PlaybackChoice?

    private var pickerPresented: Bool {
        profilesOpen || (library.server != nil && library.cinema.phase == .needsProfile &&
            library.cinema.activeProfile == nil)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let server = library.server {
                    CinemaHome(settings: { settings = true }, profiles: { profilesOpen = true },
                               play: { selection = $0 })
                        .id(ObjectIdentifier(server))
                } else {
                    WelcomeScreen(warning: library.warning) { settings = true }
                }
            }
            .navigationDestination(for: LibraryPage.self) { page in
                LibraryBrowser(page: page)
            }
            .navigationDestination(for: TVMovie.self) { movie in
                MovieDetailScreen(movie: library.movies.first { $0.id == movie.id } ?? movie, play: { selection = $0 })
            }
        }
        .fullScreenCover(isPresented: $settings) { SettingsScreen(initial: library.connection) }
        .fullScreenCover(isPresented: Binding(get: { pickerPresented }, set: { if !$0 { profilesOpen = false } })) {
            ProfilePickerView(allowDismiss: library.cinema.activeProfile != nil)
        }
        .fullScreenCover(item: $selection) { choice in
            if let server = library.server(for: choice.movie) {
                PlayerScreen(choice: choice, server: server)
            } else {
                Text("找不到这部影片所属的片库。")
                    .font(.title2).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.cinemaBase.ignoresSafeArea())
            }
        }
        .onChange(of: library.remoteOpenToken) { _, _ in
            if let choice = library.remoteOpen {
                selection = choice
                library.consumeRemoteOpen()
            }
        }
    }
}

extension Color {
    static let cinemaGold = Color(red: 1, green: 0.76, blue: 0.43)
    static let cinemaBase = Color(red: 0.029, green: 0.038, blue: 0.068)
}

struct CinemaButton: ButtonStyle {
    @Environment(\.isFocused) private var focused
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 29, weight: .semibold))
            .padding(.horizontal, 35)
            .frame(height: 68)
            .foregroundStyle(focused || prominent ? Color.cinemaBase : Color.white)
            .background(focused ? Color.white : prominent ? Color.cinemaGold : Color.white.opacity(0.14), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : focused ? 1.06 : 1)
            .shadow(color: .black.opacity(focused ? 0.38 : 0), radius: 16, y: 9)
            .animation(.easeOut(duration: 0.16), value: focused)
    }
}

struct Brand: View {
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "play.circle.fill").font(.system(size: 45)).foregroundStyle(Color.cinemaGold)
            Text("星巡影院").font(.system(size: 34, weight: .bold))
        }
    }
}

struct WelcomeScreen: View {
    let warning: String
    let connect: () -> Void
    var body: some View {
        ZStack(alignment: .leading) {
            OrbitSky()
            VStack(alignment: .leading, spacing: 0) {
                Brand()
                Spacer()
                Text("连接你的影片库").font(.system(size: 80, weight: .bold))
                Text("自动发现服务器上的影片，按类型整理海报。")
                    .font(.system(size: 33)).foregroundStyle(.white.opacity(0.77)).padding(.top, 25)
                Button(action: connect) {
                    Label("连接服务器", systemImage: "plus")
                }
                .buttonStyle(CinemaButton(prominent: true)).padding(.top, 55)
                if !warning.isEmpty { Text(warning).font(.system(size: 26)).foregroundStyle(Color.cinemaGold).padding(.top) }
                Spacer()
                Text("MP4     /     MOV     /     M4V     /     MKV")
                    .font(.system(size: 21, weight: .semibold, design: .rounded)).tracking(2).foregroundStyle(.white.opacity(0.52))
            }
            .padding(.vertical, 84).padding(.horizontal, 118)
        }
        .ignoresSafeArea()
    }
}

/// An original, scalable night sky for the disconnected and empty states.
struct OrbitSky: View {
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let center = CGPoint(x: w * 0.84, y: h * 0.63)
            let radius = h * 0.44
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
                Gradient(colors: [Color(red: 0.68, green: 0.37, blue: 0.31), Color(red: 0.18, green: 0.17, blue: 0.33), Color.cinemaBase]),
                center: CGPoint(x: w * 0.72, y: h * 0.42), startRadius: 0, endRadius: w * 0.63))
            for i in 0..<650 {
                let f = Double(i)
                let x = (sin(f * 84.441) * 177.73).truncatingRemainder(dividingBy: 1).magnitude
                let y = (cos(f * 0.79) * 95.83).truncatingRemainder(dividingBy: 1).magnitude
                let d = Double(i % 5) * 0.38 + 0.72
                context.fill(Path(ellipseIn: CGRect(x: w * x, y: h * y, width: d, height: d)),
                             with: .color(.white.opacity(0.12 + x * 0.47)))
            }
            let planet = Path(ellipseIn: CGRect(x: center.x-radius, y: center.y-radius, width: 2*radius, height: 2*radius))
            context.drawLayer { glow in
                glow.addFilter(.blur(radius: 38))
                glow.stroke(planet, with: .color(.orange.opacity(0.55)), lineWidth: 12)
            }
            func orbit(_ scale: CGFloat) -> Path {
                let ring = CGRect(x: -radius * scale, y: -radius * 0.24 * scale, width: radius * scale * 2, height: radius * 0.48 * scale)
                return Path(ellipseIn: ring).applying(CGAffineTransform(translationX: center.x, y: center.y).rotated(by: -0.49))
            }
            for i in 0..<22 {
                context.stroke(orbit(1.26 + Double(i) * 0.018), with: .color(.cinemaGold.opacity(i % 4 == 0 ? 0.31 : 0.08)), lineWidth: 2)
            }
            context.fill(planet, with: .radialGradient(Gradient(stops: [
                .init(color: Color.cinemaBase, location: 0),
                .init(color: Color(red: 0.08, green: 0.09, blue: 0.18), location: 0.63),
                .init(color: Color(red: 0.34, green: 0.22, blue: 0.29), location: 0.92),
                .init(color: Color(red: 0.97, green: 0.54, blue: 0.32), location: 0.994),
                .init(color: .cinemaGold, location: 1)
            ]), center: CGPoint(x: center.x + radius * 0.32, y: center.y + radius * 0.36),
               startRadius: 0, endRadius: radius * 1.48))
            context.drawLayer { foreground in
                foreground.translateBy(x: center.x, y: center.y)
                foreground.rotate(by: .radians(-0.49))
                foreground.clip(to: Path(CGRect(x: -w, y: 0, width: 2*w, height: h)))
                for i in 0..<85 {
                    let r = radius * (1.26 + CGFloat(i) * 0.0045)
                    let ring = Path(ellipseIn: CGRect(x: -r, y: -r * 0.24, width: 2*r, height: r * 0.48))
                    foreground.stroke(ring, with: .color(.cinemaGold.opacity(0.42 + sin(Double(i)*0.68)*0.26)), lineWidth: 1.3)
                }
            }
        }
        .overlay(LinearGradient(colors: [.cinemaBase.opacity(0.68), .clear], startPoint: .leading, endPoint: .trailing))
        .ignoresSafeArea()
    }
}
