import SwiftUI

extension Image {
    // The desktop client shares loose PNG resources with this app. SwiftUI's
    // named-image lookup expects asset catalog entries on newer iPadOS builds.
    init(desktop name: String) {
        if let image = UIImage(named: name + ".png") {
            self.init(uiImage: image)
        } else {
            self.init(systemName: "photo")
        }
    }
}

// Same light/dark palette as the desktop client's _macPanelTheme.
enum MacStyle {
    static let canvas = color(0xf6f6f8, 0x242427)
    static let surface = color(0xffffff, 0x303034)
    static let field = color(0xededf0, 0x29292c)
    static let separator = color(0xdcdce0, 0x48484d)
    static let text = color(0x1d1d1f, 0xf5f5f7)
    static let secondary = color(0x696970, 0xb1b1b8)
    static let titleBar = color(0xf3f3f5, 0x363638)

    private static func color(_ light: Int, _ dark: Int) -> Color {
        Color(uiColor: UIColor { appearance in
            let rgb = appearance.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
}

struct DesktopWallpaper: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // The photo occupies the top 1,664 rows. Anchor the bridge nearer
        // the right edge when a portrait window has to crop the panorama.
        GeometryReader { proxy in
            let size = proxy.size
            let scale = max(size.width / 4096, size.height / 1664)
            let alignment: CGFloat = size.height > size.width ? 0.71 : 0.5
            Image(desktop: "golden-gate-photo")
                .resizable()
                .frame(width: 4096 * scale, height: 2160 * scale)
                .offset(x: (size.width - 4096 * scale) * alignment, y: (size.height - 1664 * scale) / 2)
        }
        .clipped()
        .overlay(Color.black.opacity(scheme == .dark ? 0.35 : 0))
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
