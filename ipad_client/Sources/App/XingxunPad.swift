import SwiftUI

@main
struct XingxunPad: App {
    var body: some Scene {
        WindowGroup { RootScreen() }
    }
}

struct Workspace {
    let api: PadAPI?
    let initial: HostStatus?
}

private struct RootScreen: View {
    @Environment(\.scenePhase) private var phase
    @State private var address = ""
    @State private var workspace: Workspace?

    var body: some View {
        Group {
            if let workspace {
                Workbench(workspace: workspace) {
                    workspace.api?.close()
                    self.workspace = nil
                }
            } else {
                ConnectScreen(address: $address) { workspace = $0 }
            }
        }
        .overlay {
            if phase == .background {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            }
        }
    }
}

private enum Page: String, CaseIterable, Identifiable {
    case overview = "服务器概览", files = "文件", containers = "容器", shell = "终端", assistant = "AI 诊断"
    var id: Self { self }
    var icon: String {
        switch self {
        case .overview: "chart.xyaxis.line"
        case .files: "folder"
        case .containers: "shippingbox"
        case .shell: "terminal"
        case .assistant: "sparkles"
        }
    }
}

private struct Workbench: View {
    let workspace: Workspace
    let disconnect: () -> Void
    @State private var selection = Page.overview
    @State private var visited: Set<Page> = [.overview]
    @State private var collapsed = false
    @State private var showingMenu = false
    @State private var confirmExit = false
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        GeometryReader { viewport in
            let wide = viewport.size.width >= 980 && !textSize.isAccessibilitySize
            HStack(spacing: 0) {
                if wide && !collapsed {
                    sidebar.frame(width: 248)
                    Divider()
                }
                // Keep visited stacks mounted so terminal sessions, transfers and drafts
                // survive iPad window resizing and switching tools.
                ZStack {
                    ForEach(Page.allCases.filter(visited.contains)) { page in
                        let visible = selection == page
                        NavigationStack {
                            content(page)
                                .navigationTitle(workspace.api == nil ? "\(page.rawValue) · 离线演示" : page.rawValue)
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar {
                                    ToolbarItem(placement: .topBarLeading) {
                                        Button {
                                            if wide { withAnimation { collapsed.toggle() } }
                                            else { showingMenu.toggle() }
                                        } label: {
                                            Image(systemName: "sidebar.left")
                                        }
                                        .accessibilityLabel("切换侧栏")
                                        .accessibilityIdentifier("sidebar.toggle")
                                        .keyboardShortcut("s", modifiers: [.command, .control])
                                        .popover(isPresented: Binding(
                                            get: { showingMenu && visible && !wide },
                                            set: { showingMenu = $0 }
                                        )) {
                                            sidebar.frame(idealWidth: 300, idealHeight: 540)
                                                .presentationDetents([.medium, .large])
                                        }
                                    }
                                }
                        }
                        .opacity(visible ? 1 : 0)
                        .disabled(!visible)
                        .allowsHitTesting(visible)
                        .accessibilityHidden(!visible)
                    }
                }
            }
            .onChange(of: wide) { _, _ in showingMenu = false }
            .background {
                ForEach(Array(Page.allCases.enumerated()), id: \.offset) { index, page in
                    Button(page.rawValue) { select(page) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
                .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image("Brand").resizable().frame(width: 38, height: 38)
                    .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 11))
                Text("星巡运维").font(.title3.bold())
            }
            .padding(22)
            List {
                Section("工作区") {
                    ForEach(Page.allCases) { page in
                        Button { select(page) } label: {
                            Label(page.rawValue, systemImage: page.icon)
                                .fontWeight(page == selection ? .semibold : .regular)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("page.\(page.icon)")
                        .accessibilityAddTraits(selection == page ? .isSelected : [])
                        .foregroundStyle(selection == page ? Color.accentColor : Color.primary)
                        .listRowBackground(
                            Capsule().fill(selection == page ? Color.accentColor.opacity(0.12) : Color.clear)
                                .padding(.vertical, 2)
                        )
                        .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(workspace.initial?.host ?? workspace.api?.base.host ?? "星巡服务")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                if let api = workspace.api {
                    Text(api.base.absoluteString).font(.caption)
                        .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
                Button {
                    confirmExit = true
                } label: {
                    Label(workspace.api == nil ? "退出离线演示" : "断开连接", systemImage: "rectangle.portrait.and.arrow.right")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("disconnect")
            }
            .padding(.horizontal, 22).padding(.vertical, 12)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground).ignoresSafeArea())
        .alert(workspace.api == nil ? "退出离线演示？" : "断开服务器连接？", isPresented: $confirmExit) {
            Button("取消", role: .cancel) {}
            Button("确认退出", role: .destructive, action: disconnect)
        } message: {
            Text("当前会话的终端、传输和诊断将结束，未保存的内容会丢失。")
        }
    }

    private func select(_ page: Page) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        showingMenu = false
        visited.insert(page)
        selection = page
    }

    @ViewBuilder private func content(_ page: Page) -> some View {
        let api = workspace.api
        switch page {
        case .overview: OverviewScreen(api: api, initial: workspace.initial, active: selection == page)
        case .files: FilesScreen(api: api, active: selection == page)
        case .containers: ContainersScreen(api: api, active: selection == page)
        case .shell: ShellScreen(api: api)
        case .assistant: AssistantScreen(api: api)
        }
    }
}
