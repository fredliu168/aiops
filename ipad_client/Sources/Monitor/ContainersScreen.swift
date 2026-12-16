import SwiftUI

struct DockerContainer: Identifiable, Decodable {
    let id, name, image: String
    var state, status: String
    let ports: String?

    enum CodingKeys: String, CodingKey {
        case id = "ID", name = "Names", image = "Image", state = "State", status = "Status", ports = "Ports"
    }

    var running: Bool { state == "running" }
    var indicator: Color {
        if status.contains("(unhealthy)") || state == "dead" { return .red }
        if state == "restarting" || state == "paused" { return .orange }
        return running ? .green : .gray
    }
    var portLabel: String { ports.flatMap { $0.isEmpty ? nil : $0 } ?? "未映射端口" }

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
        query.isEmpty || [name, image, id, state, stateLabel, status, ports ?? ""].contains {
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
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var rows: [DockerContainer]?
    @State private var updated: Date?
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
        GeometryReader { geometry in
            let width = geometry.size.width
            let compact = width < 720 || typeSize > .xLarge
            let stacked = width < 480 || typeSize.isAccessibilitySize
            let items = filtered
            VStack(spacing: 0) {
                controls(narrow: width < 620 || typeSize > .xLarge)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(MacStyle.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding()
                        }
                        if let result {
                            HStack {
                                Text(result).font(.footnote)
                                Spacer()
                                Button("关闭提示", systemImage: "xmark.circle.fill") { self.result = nil }
                                    .labelStyle(.iconOnly).foregroundStyle(MacStyle.secondary)
                                    .frame(width: 44, height: 44)
                            }
                            .padding(.leading, 16)
                        }
                        if rows == nil && error == nil {
                            ProgressView("正在读取容器…").frame(maxWidth: .infinity).padding()
                        } else if items.isEmpty && error == nil {
                            ContentUnavailableView(rows?.isEmpty == true ? "暂无容器" : "没有匹配的容器",
                                                   systemImage: "shippingbox")
                        } else if !items.isEmpty {
                            Section {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, row in
                                    HStack(spacing: 10) {
                                        if stacked { summary(row) }
                                        else { columns(row, compact: compact) }
                                        commands(row)
                                    }
                                    .font(.footnote)
                                    .padding(.leading, 8).padding(.trailing, 4).padding(.vertical, 5)
                                    .background(index.isMultiple(of: 2) ? Color.clear : MacStyle.canvas,
                                                in: RoundedRectangle(cornerRadius: 7))
                                    .padding(.horizontal, 8)
                                }
                            } header: {
                                if !stacked { tableHeader(compact: compact) }
                            }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await read() }
                if let rows, geometry.size.height >= 280 {
                    Divider()
                    HStack {
                        Text("显示 \(items.count) 个容器，共 \(rows.count) 个")
                        Spacer()
                        if let updated {
                            Text("更新于 \(updated.formatted(date: .omitted, time: .standard))")
                                .monospacedDigit().lineLimit(1)
                        }
                    }
                    .font(.caption).foregroundStyle(MacStyle.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(MacStyle.canvas)
                }
            }
            .foregroundStyle(MacStyle.text).background(MacStyle.surface)
        }
        .macWindowToolbar {
            Button("刷新容器", systemImage: "arrow.clockwise") { Task { await read() } }
                .disabled(busy)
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

    private func controls(narrow: Bool) -> some View {
        let layout = narrow ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            if !narrow {
                Image(desktop: "docker").resizable().scaledToFit()
                    .frame(width: 32, height: 32).accessibilityHidden(true)
            }
            filters.frame(maxWidth: narrow ? .infinity : 300)
            if !narrow { Spacer(minLength: 0) }
            search.frame(maxWidth: narrow ? .infinity : 300)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var search: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(MacStyle.secondary)
            TextField("搜索容器、镜像或端口", text: $query)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).foregroundStyle(MacStyle.secondary)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 10).frame(minHeight: 36)
        .background(MacStyle.field, in: RoundedRectangle(cornerRadius: 8))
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

    private func tableHeader(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Text(compact ? "名称 / 镜像" : "名称").frame(maxWidth: .infinity, alignment: .leading)
            if !compact { Text("镜像").frame(maxWidth: .infinity, alignment: .leading) }
            Text(compact ? "状态 / 端口" : "状态").frame(maxWidth: .infinity, alignment: .leading)
            if !compact { Text("端口").frame(maxWidth: .infinity, alignment: .leading) }
            Text("操作").frame(width: 44)
        }
        .font(.footnote.weight(.medium)).foregroundStyle(MacStyle.secondary)
        .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 7)
        .background(MacStyle.canvas)
        .overlay(alignment: .bottom) { MacStyle.separator.frame(height: 0.5) }
    }

    @ViewBuilder
    private func columns(_ row: DockerContainer, compact: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "cube").font(.body).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                if compact { Text(row.image).foregroundStyle(MacStyle.secondary).lineLimit(1) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if !compact {
            Text(row.image).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        VStack(alignment: .leading, spacing: 3) {
            status(row, showDetail: compact)
            Text(compact ? row.portLabel : row.status)
                .foregroundStyle(MacStyle.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        if !compact {
            Text(row.portLabel).lineLimit(2).foregroundStyle(MacStyle.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func summary(_ row: DockerContainer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(row.image).foregroundStyle(MacStyle.secondary).lineLimit(1)
            status(row, showDetail: true)
            Text(row.portLabel).foregroundStyle(MacStyle.secondary).lineLimit(2)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ row: DockerContainer, showDetail: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(row.indicator).frame(width: 8, height: 8)
            Text(row.stateLabel).lineLimit(1).layoutPriority(1)
            if showDetail {
                Text(row.status).foregroundStyle(MacStyle.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func commands(_ row: DockerContainer) -> some View {
        if updatingID == row.id {
            ProgressView().controlSize(.small).frame(width: 44, height: 44)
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
                Image(systemName: "ellipsis.circle").font(.title3)
                    .foregroundStyle(MacStyle.secondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("\(row.name) 容器操作")
        }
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
            updated = Date()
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
