import SwiftUI

@main
struct XingxunPad: App {
    var body: some Scene {
        WindowGroup { Workbench() }
    }
}

private struct Workbench: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sessions = ServerSessions()
    @State private var appearance: ColorScheme?
    @State private var help = false
    @State private var confirmExit = false
    @State private var closing: DesktopPage?

    private var workspace: Workspace? { sessions.current }
    private var desktop: DesktopState {
        get { sessions.desktop }
        nonmutating set { sessions.desktop = newValue }
    }
    private var demo: Bool { workspace != nil && workspace?.api == nil }

    var body: some View {
        GeometryReader { viewport in
            VStack(spacing: 0) {
                menuBar(width: viewport.size.width)
                GeometryReader { proxy in
                    ZStack {
                        ForEach(sessions.items) { session in
                            let active = session.id == sessions.selection
                            desktopArea(proxy.size, session: session, layout: session.desktop)
                                .opacity(active ? 1 : 0)
                                .disabled(!active)
                                .allowsHitTesting(active)
                                .accessibilityHidden(!active)
                        }
                        if workspace == nil {
                            desktopArea(proxy.size, session: nil, layout: desktop)
                        }
                    }
                }
                if workspace != nil && viewport.size.height >= 440 {
                    Dock(desktop: desktop, select: show)
                        .padding(.bottom, 4)
                }
            }
        }
        .foregroundStyle(MacStyle.text)
        .background { DesktopWallpaper() }
        .preferredColorScheme(appearance)
        .overlay {
            if phase == .background { MacStyle.canvas.ignoresSafeArea() }
        }
        .alert(demo ? "退出离线演示？" : "断开服务器连接？", isPresented: $confirmExit) {
            Button("取消", role: .cancel) {}
            Button("确认退出", role: .destructive) {
                sessions.disconnect()
            }
        } message: {
            Text("\(workspace?.menuLabel ?? "") 的终端、传输和诊断将结束，未保存的内容会丢失。")
        }
        .alert("关闭\(closing?.rawValue ?? "")窗口？", isPresented: Binding(
            get: { closing != nil }, set: { if !$0 { closing = nil } }
        ), presenting: closing) { page in
            Button("取消", role: .cancel) {}
            Button("关闭窗口", role: .destructive) { desktop.close(page) }
        } message: { page in
            Text("\(page.closeWarning ?? "")如需稍后继续，请使用最小化。")
        }
        .alert("使用星巡运维", isPresented: $help) {
            Button("完成", role: .cancel) {}
        } message: {
            Text("输入星巡服务的 HTTPS 地址和连接密钥，或选择离线演示。使用顶栏的服务器菜单添加或切换服务器，各台服务器的窗口独立保留。\n\n点 Dock 图标打开或恢复工具，也可按 ⌘1 至 ⌘5 切换。红色关闭窗口，黄色最小化，绿色切换最大化。\n\n宽屏时可拖动标题栏移动窗口，拖动右下角调整大小。轻点桌面空白处收起所有窗口。")
        }
        .onChange(of: sessions.selection) { _, _ in dismissKeyboard() }
        .onChange(of: desktop.front) { _, _ in dismissKeyboard() }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func desktopArea(_ size: CGSize, session: Workspace?, layout: DesktopState) -> some View {
        ZStack {
            Color.clear.contentShape(Rectangle()).onTapGesture { desktop.minimizeAll() }
            if layout.front == nil {
                let page: DesktopPage = session == nil ? .connect : layout.windows.last ?? .overview
                Button { show(page) } label: {
                    VStack(spacing: 4) {
                        Image(desktop: page.image).resizable().scaledToFit().frame(width: 64, height: 64)
                        Text(page.rawValue).font(.subheadline.bold())
                            .foregroundStyle(.white).shadow(color: .black, radius: 3, y: 1)
                    }
                    .padding(10)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("desktop.restore")
            }

            // Use stable identities even when windows change order. Hiding the
            // background windows in a narrow scene keeps the workspace intact.
            ForEach(layout.windows) { page in
                let front = sessions.selection == session?.id && layout.front == page
                let visible = front || (size.width >= 720 && size.height >= 435 && !layout.minimized.contains(page))
                MacWindow(page: page, area: size, front: front, zoomed: layout.zoomed.contains(page),
                          focus: { show(page) }, close: { close(page) },
                          minimize: { desktop.minimize(page) }, zoom: { desktop.zoom(page) }) {
                    content(page, session: session, front: front)
                }
                .zIndex(Double(layout.windows.firstIndex(of: page) ?? 0) + 1)
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func menuBar(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Menu {
                if workspace == nil {
                    Button("连接服务器", systemImage: "server.rack") { show(.connect) }
                } else {
                    if let url = workspace?.api?.base.absoluteString { Text(url) }
                    Button(demo ? "退出离线演示" : "断开连接", systemImage: "power") { confirmExit = true }
                }
                Button("使用帮助", systemImage: "questionmark.circle") { help = true }
            } label: {
                HStack(spacing: 8) {
                    Image(desktop: "app_icon").resizable().frame(width: 24, height: 24)
                    if width >= 500 { Text("星巡运维").fontWeight(.semibold) }
                }
                .padding(.horizontal, 9).frame(minHeight: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("星巡运维")
            .accessibilityIdentifier("desktop.app")
            Menu {
                Picker("外观", selection: $appearance) {
                    Text("跟随系统").tag(nil as ColorScheme?)
                    Text("浅色").tag(ColorScheme.light as ColorScheme?)
                    Text("深色").tag(ColorScheme.dark as ColorScheme?)
                }
                if let front = desktop.front {
                    Button(desktop.zoomed.contains(front) ? "还原窗口" : "最大化", systemImage: "arrow.up.left.and.arrow.down.right") {
                        desktop.zoom(front)
                    }
                }
            } label: { menuTitle("显示") }
            .accessibilityIdentifier("desktop.view")
            Menu {
                ForEach(workspace == nil ? [.connect] : DesktopPage.tools) { page in
                    Button { show(page) } label: {
                        if desktop.front == page {
                            Label(page.rawValue, systemImage: "checkmark")
                        } else {
                            Text(page.rawValue)
                        }
                    }
                }
                if let page = desktop.front {
                    Divider()
                    Button("最小化") { desktop.minimize(page) }.keyboardShortcut("m")
                    Button("关闭窗口") { close(page) }.keyboardShortcut("w")
                    Button("显示桌面") { desktop.minimizeAll() }
                }
            } label: { menuTitle("窗口") }
            .accessibilityIdentifier("desktop.windows")
            if width >= 650 {
                Button { help = true } label: { menuTitle("帮助") }
            }
            Spacer(minLength: 4)
            if !sessions.items.isEmpty { serverMenu(width: width) }
            if workspace != nil {
                Button { confirmExit = true } label: {
                    Image(systemName: "power")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 40).contentShape(Rectangle())
                }
                .accessibilityLabel(demo ? "退出离线演示" : "断开连接")
                .accessibilityIdentifier("disconnect")
            }
        }
        .lineLimit(1)
        .font(.system(size: 14))
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .background(.regularMaterial, ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) { Color.black.opacity(0.14).frame(height: 0.5) }
    }

    private func serverMenu(width: CGFloat) -> some View {
        Menu {
            Section("已连接") {
                ForEach(sessions.items) { session in
                    Button {
                        sessions.select(session)
                    } label: {
                        if session.id == sessions.selection {
                            Label(session.menuLabel, systemImage: "checkmark")
                        } else {
                            Text(verbatim: session.menuLabel)
                        }
                    }
                }
            }
            Button("添加或管理服务器", systemImage: "plus") { sessions.showConnection() }
                .accessibilityIdentifier("servers.add")
        } label: {
            HStack(spacing: 6) {
                if workspace?.api?.allowInvalidCertificate == true {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    if width >= 620 { Text("证书未验证").foregroundStyle(.orange).fixedSize() }
                } else {
                    Image(systemName: demo ? "wifi.slash" : "server.rack")
                }
                Text(workspace?.title ?? "切换服务器").truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            .font(.system(size: 13, weight: .medium))
            .frame(minHeight: 40)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("切换服务器")
        .accessibilityValue(workspace?.menuLabel ?? "添加连接")
        .accessibilityIdentifier("servers.switch")
    }

    private func menuTitle(_ title: String) -> some View {
        Text(title).padding(.horizontal, 11).frame(minHeight: 40).contentShape(Rectangle())
    }

    private func show(_ page: DesktopPage) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { desktop.show(page) }
    }

    private func close(_ page: DesktopPage) {
        if page.closeWarning != nil { closing = page } else { desktop.close(page) }
    }

    @ViewBuilder private func content(_ page: DesktopPage, session: Workspace?, front: Bool) -> some View {
        if page == .connect {
            ConnectScreen(connected: sessions.items.compactMap { $0.api?.base }) { sessions.open($0) }
        } else if let workspace = session {
            let api = workspace.api
            switch page {
            case .overview: OverviewScreen(api: api, initial: workspace.initial, active: front)
            case .files: FilesScreen(api: api, active: front)
            case .containers: ContainersScreen(api: api, active: front)
            case .shell: ShellScreen(api: api, active: front)
            case .assistant: AssistantScreen(api: api)
            case .connect: EmptyView()
            }
        }
    }
}

private struct Dock: View {
    let desktop: DesktopState
    let select: (DesktopPage) -> Void
    @State private var hovered: DesktopPage?

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(DesktopPage.tools.enumerated()), id: \.element) { index, page in
                let front = desktop.front == page
                let open = desktop.windows.contains(page)
                Button { select(page) } label: {
                    VStack(spacing: 1) {
                        Image(desktop: page.image).resizable().scaledToFit()
                            .frame(width: 50, height: 50)
                            .scaleEffect(hovered == page ? 1.12 : 1)
                        Circle().fill(open ? MacStyle.text : .clear)
                            .frame(width: 5, height: 5)
                    }
                    .frame(width: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(page.identifier)
                .accessibilityLabel(page.rawValue)
                .accessibilityValue(desktop.minimized.contains(page) ? "已最小化" : (open ? "已打开" : ""))
                .accessibilityAddTraits(front ? .isSelected : [])
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                .help(page.rawValue)
                .onHover { hovered = $0 ? page : nil }
            }
        }
        .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 21, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(.white.opacity(0.48)) }
        .shadow(color: .black.opacity(0.24), radius: 9, y: 3)
    }
}
