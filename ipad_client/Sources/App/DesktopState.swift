import Foundation

enum DesktopPage: String, CaseIterable, Identifiable {
    case connect = "连接服务器"
    case overview = "服务器概览"
    case files = "文件管理"
    case containers = "Docker 容器"
    case shell = "终端"
    case assistant = "AI 诊断"

    var id: Self { self }
    static let tools: [Self] = [.overview, .files, .containers, .shell, .assistant]

    var image: String {
        switch self {
        case .connect: "servers"
        case .overview: "overview"
        case .files: "files"
        case .containers: "docker"
        case .shell: "shell"
        case .assistant: "playground"
        }
    }

    var identifier: String {
        switch self {
        case .connect: "page.connect"
        case .overview: "page.chart.xyaxis.line"
        case .files: "page.folder"
        case .containers: "page.shippingbox"
        case .shell: "page.terminal"
        case .assistant: "page.sparkles"
        }
    }

    var closeWarning: String? {
        switch self {
        case .files: "正在进行的文件传输将取消。"
        case .shell: "当前终端会话将结束，命令历史和草稿会丢失。"
        case .assistant: "当前诊断对话和草稿会丢失。"
        default: nil
        }
    }
}

// The order is back to front. A minimized window remains mounted, including
// its terminal or transfer. Only close removes it from the SwiftUI hierarchy.
struct DesktopState {
    private(set) var windows: [DesktopPage]
    private(set) var minimized = Set<DesktopPage>()
    private(set) var zoomed = Set<DesktopPage>()

    init(_ initial: DesktopPage) { windows = [initial] }

    var front: DesktopPage? { windows.last { !minimized.contains($0) } }

    mutating func show(_ page: DesktopPage) {
        minimized.remove(page)
        windows.removeAll { $0 == page }
        windows.append(page)
    }

    mutating func minimize(_ page: DesktopPage) {
        if windows.contains(page) { minimized.insert(page) }
    }

    mutating func minimizeAll() { minimized = Set(windows) }

    mutating func close(_ page: DesktopPage) {
        windows.removeAll { $0 == page }
        minimized.remove(page)
        zoomed.remove(page)
    }

    mutating func zoom(_ page: DesktopPage) {
        show(page)
        if !zoomed.insert(page).inserted { zoomed.remove(page) }
    }
}

// Persist relative position and the requested size, not a keyboard-constrained
// frame. Rotation or a transient split view must never strand the title bar.
struct WindowPlacement {
    var position: CGPoint
    var size: CGSize?

    init(_ page: DesktopPage) {
        switch page {
        case .connect, .overview: position = CGPoint(x: 0.5, y: 0.5)
        case .files: position = CGPoint(x: 0.28, y: 0.2)
        case .containers: position = CGPoint(x: 0.74, y: 0.68)
        case .shell: position = CGPoint(x: 0.14, y: 0.78)
        case .assistant: position = CGPoint(x: 0.84, y: 0.12)
        }
    }

    func frame(for page: DesktopPage, in area: CGSize, zoomed: Bool) -> CGRect {
        guard !zoomed else { return CGRect(origin: .zero, size: area) }
        let login = page == .connect
        let compact = area.width < 720 || area.height < 435
        let pad: CGFloat = compact ? 4 : 12
        let available = CGSize(width: max(0, area.width - pad * 2), height: max(0, area.height - pad * 2))
        let preferred: CGSize
        if login {
            preferred = CGSize(width: 508, height: 500)
        } else if compact {
            preferred = available
        } else if let size {
            preferred = size
        } else {
            let portrait = area.height > area.width
            let width = portrait ? area.width * 0.94 : min(1160, max(744, area.width * 0.81))
            let height = portrait ? min(1120, area.height * 0.94) : min(820, area.height * 0.91)
            preferred = CGSize(width: width, height: height)
        }
        let width = min(available.width, preferred.width)
        let height = min(available.height, preferred.height)
        return CGRect(x: pad + (available.width - width) * position.x,
                      y: pad + (available.height - height) * position.y,
                      width: width, height: height).integral
    }

    mutating func move(_ origin: CGPoint, size: CGSize, in area: CGSize) {
        func fraction(_ value: CGFloat, _ travel: CGFloat) -> CGFloat {
            guard travel > 0 else { return 0.5 }
            return min(1, max(0, (value - 12) / travel))
        }
        position = CGPoint(x: fraction(origin.x, area.width - size.width - 24),
                           y: fraction(origin.y, area.height - size.height - 24))
    }

    mutating func resize(_ rect: CGRect, in area: CGSize) {
        let next = CGSize(width: min(max(510, rect.size.width), area.width - rect.origin.x - 12),
                          height: min(max(316, rect.size.height), area.height - rect.origin.y - 12))
        size = next
        move(rect.origin, size: next, in: area)
    }
}
