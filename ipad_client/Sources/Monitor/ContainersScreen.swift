import SwiftUI

struct DockerContainer: Identifiable, Decodable {
    let id, name, image: String
    var state, status: String
    let ports: String?

    enum CodingKeys: String, CodingKey {
        case id = "ID", name = "Names", image = "Image", state = "State", status = "Status", ports = "Ports"
    }

    var running: Bool { state == "running" }
    var stateLabel: String {
        switch state {
        case "running": return "运行中"
        case "exited": return "已停止"
        case "created": return "已创建"
        case "restarting": return "重启中"
        case "paused": return "已暂停"
        case "dead": return "已失效"
        default: return state
        }
    }

    var actions: [ContainerAction] {
        guard !id.isEmpty else { return [] }
        switch state {
        case "running", "restarting": return [.stop]
        case "exited", "created": return [.start, .remove]
        case "dead": return [.remove]
        default: return []
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [name, image, id, state, stateLabel, ports ?? ""].contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    static let demo = [
        DockerContainer(id: "62e98bc9313c", name: "gateway", image: "nginx:1.27", state: "running",
                        status: "Up 3 days", ports: "0.0.0.0:443 → 443/tcp"),
        DockerContainer(id: "a5312f7cc20b", name: "postgres", image: "postgres:16", state: "running",
                        status: "Up 3 days (healthy)", ports: "5432/tcp"),
        DockerContainer(id: "6a37a81c3722", name: "redis", image: "redis:7-alpine", state: "running",
                        status: "Up 2 days", ports: "6379/tcp"),
        DockerContainer(id: "3bdc9d75a4be", name: "backup", image: "alpine:3.21", state: "exited",
                        status: "Exited (0) 2 hours ago", ports: nil)
    ]
}

enum ContainerAction: String {
    case start, stop, remove

    var title: String {
        switch self {
        case .start: return "启动"
        case .stop: return "停止"
        case .remove: return "删除"
        }
    }

    var warning: String {
        switch self {
        case .start: return "将按现有配置启动此容器。"
        case .stop: return "容器内的服务会中断，可稍后重新启动。"
        case .remove: return "容器及可写层中的数据将永久删除。镜像和挂载的数据卷会保留。"
        }
    }
}

private struct ContainerChange: Identifiable {
    let id = UUID()
    let target: DockerContainer
    let action: ContainerAction
}

struct ContainersScreen: View {
    let api: PadAPI?
    let active: Bool
    @Environment(\.scenePhase) private var phase
    @State private var rows: [DockerContainer]?
    @State private var query = ""
    @State private var filter: Bool?
    @State private var loading = false
    @State private var error: String?
    @State private var result: String?
    @State private var change: ContainerChange?
    @State private var updatingID: String?

    private var visible: Bool { active && phase == .active }
    private var busy: Bool { loading || change != nil || updatingID != nil }
    private var filtered: [DockerContainer] {
        (rows ?? []).filter { row in (filter == nil || row.running == filter) && row.matches(query) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { search.frame(minWidth: 260); filters.frame(width: 320) }
                    VStack(spacing: 12) { search; filters }
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                if let result {
                    HStack {
                        Text(result).font(.subheadline)
                        Spacer()
                        Button("关闭提示", systemImage: "xmark.circle.fill") { self.result = nil }
                            .labelStyle(.iconOnly).foregroundStyle(.secondary)
                    }
                }
                if rows == nil && error == nil {
                    ProgressView("正在读取容器…").frame(maxWidth: .infinity).padding()
                } else if filtered.isEmpty && error == nil {
                    ContentUnavailableView(rows?.isEmpty == true ? "暂无容器" : "没有匹配的容器", systemImage: "shippingbox")
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 16)], spacing: 16) {
                        ForEach(filtered) { row in card(row) }
                    }
                }
            }
            .padding(20).frame(maxWidth: 1280).frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await read() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新容器", systemImage: "arrow.clockwise") { Task { await read() } }
                    .disabled(busy)
            }
        }
        .task(id: visible) {
            guard visible else { return }
            while !Task.isCancelled {
                await read()
                if api == nil { break }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        .alert(item: $change) { request in
            let row = request.target, action = request.action
            let title = Text("确认\(action.title)")
            let submit = {
                guard updatingID == nil else { return }
                updatingID = row.id
                Task { await apply(request) }
            }
            return Alert(
                title: Text("\(action.title)容器「\(row.name)」？"),
                message: Text("\(row.image) · \(row.id.prefix(12))\n\n\(action.warning)"),
                primaryButton: action == .start ? .default(title, action: submit) : .destructive(title, action: submit),
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    private var search: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索容器、镜像或端口", text: $query)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).frame(minHeight: 44)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var filters: some View {
        let count = rows?.count ?? 0, running = rows?.filter(\.running).count ?? 0
        return Picker("容器状态", selection: $filter) {
            Text("全部 \(count)").tag(nil as Bool?)
            Text("运行中 \(running)").tag(true as Bool?)
            Text("其他 \(count - running)").tag(false as Bool?)
        }
        .pickerStyle(.segmented)
    }

    private func card(_ row: DockerContainer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "shippingbox.fill").foregroundStyle(Color.accentColor)
                Text(row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if updatingID == row.id {
                    ProgressView().frame(width: 44, height: 44)
                } else {
                    Menu {
                        ForEach(row.actions, id: \.self) { action in
                            Button(action.title, role: action == .remove ? .destructive : nil) {
                                // A menu may stay open across an automatic refresh.
                                guard !busy, error == nil,
                                      let current = rows?.first(where: { $0.id == row.id }),
                                      current.actions.contains(action) else { return }
                                change = ContainerChange(target: current, action: action)
                            }
                            .disabled(busy || error != nil)
                        }
                        Button("复制容器 ID", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.id }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("\(row.name) 容器操作")
                }
            }
            Text(row.image).font(.system(.subheadline, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            HStack {
                Circle().fill(row.running ? Color.green : .secondary).frame(width: 8, height: 8)
                Text(row.stateLabel).fontWeight(.medium).layoutPriority(1)
                Text(row.status).foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.subheadline)
            Divider()
            Label(row.ports.flatMap { $0.isEmpty ? nil : $0 } ?? "未映射端口", systemImage: "network")
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.init(top: 8, leading: 16, bottom: 18, trailing: 12))
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }

    @MainActor
    private func read() async {
        guard !busy else { return }
        guard let api else {
            if rows == nil { rows = DockerContainer.demo }
            return
        }
        loading = true
        defer { loading = false }
        do {
            let list = try await api.call(["op": "docker", "action": "containers"], as: [DockerContainer].self)
            try Task.checkCancellation()
            rows = list
            error = nil
        } catch {
            if !Task.isCancelled { self.error = "读取容器失败。\(error.localizedDescription)" }
        }
    }

    @MainActor
    private func apply(_ request: ContainerChange) async {
        let row = request.target, action = request.action
        result = nil
        do {
            if let api {
                try await api.execute(["op": "docker", "action": action.rawValue, "id": row.id])
            } else if let index = rows?.firstIndex(where: { $0.id == row.id }) {
                if action == .remove {
                    rows?.remove(at: index)
                } else {
                    rows?[index].state = action == .start ? "running" : "exited"
                    rows?[index].status = "演示"
                }
            }
            result = "已\(action.title) \(row.name)"
        } catch {
            result = "\(action.title) \(row.name) 失败，请核对实际状态。\n\(error.localizedDescription)"
        }
        // Refresh after errors too. A timeout can arrive after Docker has already changed state.
        updatingID = nil
        await read()
    }
}
