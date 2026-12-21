import SwiftUI

/// Full-screen manager for SMB/WebDAV libraries registered on the hub server.
/// Passwords are write-only: the list only knows whether one is stored.
struct ExternalSourcesView: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var error: String?
    @State private var pendingDelete: ExternalSource?
    @State private var form: ExternalFormContext?
    @State private var task: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.cinemaBase.ignoresSafeArea()
            if let form {
                ExternalSourceFormView(
                    source: form.source,
                    onCancel: { self.form = nil },
                    onSaved: { _ in
                        self.form = nil
                        load()
                    }
                )
                .environmentObject(library)
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if !library.externalError.isEmpty { errorCard }
                    content
                    footer
                }
                .padding(.horizontal, 70)
                .padding(.vertical, 44)
            }
        }
        .onAppear { if form == nil { load() } }
        .onDisappear { task?.cancel() }
        .alert("删除外部片库？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) { deletePending() }
        } message: {
            Text("将移除这个片库的配置并停止扫描它的影片。NAS 上的文件、片库缓存和已同步的观影记录不会被删除。")
        }
        .alert("外部片库", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {
            Button("好") { error = nil }
        } message: { Text(error ?? "") }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text("SMB / WebDAV 片库").font(.system(size: 50, weight: .bold))
                Text("由星巡服务端网关读取 NAS 上的 SMB 共享或 WebDAV 目录，和本地片库一起扫描、搜索与播放。")
                    .font(.system(size: 23)).foregroundStyle(.white.opacity(0.66))
            }
            Spacer(minLength: 20)
            Button("完成") { task?.cancel(); dismiss() }
                .buttonStyle(CinemaButton())
        }
    }

    private var errorCard: some View {
        HStack(spacing: 18) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26)).foregroundStyle(Color.cinemaGold)
            Text(library.externalError).font(.system(size: 23)).foregroundStyle(.white.opacity(0.86))
            Spacer(minLength: 16)
            Button("重试") { load() }.buttonStyle(ExternalActionButtonStyle())
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private var content: some View {
        if loading && library.externalSources.isEmpty {
            VStack(spacing: 18) {
                Spacer()
                ProgressView()
                Text("正在读取外部片库…").font(.system(size: 24)).foregroundStyle(.white.opacity(0.7))
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if library.externalSources.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(library.externalSources) { source in
                        row(source)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 64)).foregroundStyle(Color.cinemaGold.opacity(0.9))
            Text("还没有 SMB / WebDAV 片库").font(.system(size: 34, weight: .semibold))
            Text(library.connections.isEmpty
                ? "请先返回并连接星巡服务器，再添加外部片库。"
                : "添加一个 NAS 共享后，Apple TV 会通过星巡服务端读取它，不需要在电视上安装额外的客户端。")
                .font(.system(size: 23)).foregroundStyle(.white.opacity(0.64))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 900)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 22) {
            Button {
                error = nil
                form = ExternalFormContext(source: nil)
            } label: {
                Label("添加外部片库", systemImage: "plus")
            }
            .buttonStyle(CinemaButton(prominent: true))
            .disabled(library.connections.isEmpty)
            Button("重新载入") { load() }.buttonStyle(ExternalActionButtonStyle())
            if loading && !library.externalSources.isEmpty {
                ProgressView().scaleEffect(0.8)
            }
            Spacer()
            Text("已配置 \(library.externalSources.count) 个 · 每个服务端最多 16 个")
                .font(.system(size: 20)).foregroundStyle(.white.opacity(0.5))
        }
    }

    private func row(_ source: ExternalSource) -> some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    Text(source.protocolTitle)
                        .font(.system(size: 17, weight: .bold))
                        .padding(.horizontal, 13)
                        .frame(height: 28)
                        .foregroundStyle(Color.cinemaBase)
                        .background(Color.cinemaGold, in: Capsule())
                    Text(source.name).font(.system(size: 28, weight: .semibold))
                    if source.hasPassword {
                        Label("已保存密码", systemImage: "lock.fill")
                            .font(.system(size: 17)).foregroundStyle(.white.opacity(0.55))
                    } else {
                        Text("无已保存密码").font(.system(size: 17)).foregroundStyle(.white.opacity(0.42))
                    }
                }
                Text(source.url)
                    .font(.system(size: 20)).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
                HStack(spacing: 20) {
                    Text(source.root.isEmpty ? "根目录：分享根目录" : "根目录：\(source.root)")
                    Text(source.username.isEmpty ? "用户：未设置" : "用户：\(source.username)")
                }
                .font(.system(size: 18)).foregroundStyle(.white.opacity(0.54))
            }
            Spacer(minLength: 16)
            Button("编辑") {
                error = nil
                form = ExternalFormContext(source: source)
            }
            .buttonStyle(ExternalActionButtonStyle())
            Button("删除") { pendingDelete = source }
                .buttonStyle(ExternalActionButtonStyle())
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 16)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
    }

    private func load() {
        task?.cancel()
        loading = true
        error = nil
        task = Task {
            await library.reloadExternalSources()
            guard !Task.isCancelled else { return }
            loading = false
        }
    }

    private func deletePending() {
        guard let source = pendingDelete else { return }
        pendingDelete = nil
        task?.cancel()
        loading = true
        task = Task {
            do {
                try await library.deleteExternalSource(source.id)
            } catch {
                if !Task.isCancelled { self.error = ExternalSupport.message(for: error) }
            }
            if !Task.isCancelled { loading = false }
        }
    }
}

private struct ExternalFormContext: Identifiable {
    let id = UUID()
    let source: ExternalSource?
}

/// Add/edit form. Leaving the password field blank on an existing source keeps
/// the stored password; the toggle sends an explicit empty password instead.
private struct ExternalSourceFormView: View {
    @EnvironmentObject private var library: Library
    let source: ExternalSource?
    let onCancel: () -> Void
    let onSaved: (ExternalSource) -> Void

    @State private var name: String
    @State private var protocolChoice: ExternalProtocol
    @State private var url: String
    @State private var root: String
    @State private var username: String
    @State private var password = ""
    @State private var clearPassword = false
    @State private var saving = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    init(source: ExternalSource?, onCancel: @escaping () -> Void,
         onSaved: @escaping (ExternalSource) -> Void) {
        self.source = source
        self.onCancel = onCancel
        self.onSaved = onSaved
        _name = State(initialValue: source?.name ?? "")
        _protocolChoice = State(initialValue: ExternalProtocol(rawValue: source?.protocolName.lowercased() ?? "") ?? .webdav)
        _url = State(initialValue: source?.url ?? "")
        _root = State(initialValue: source?.root ?? "")
        _username = State(initialValue: source?.username ?? "")
    }

    private var isEditing: Bool { source != nil }
    private var hasStoredPassword: Bool { source?.hasPassword == true }

    var body: some View {
        ZStack {
            Color.cinemaBase.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(isEditing ? "编辑外部片库" : "添加外部片库")
                        .font(.system(size: 46, weight: .bold))
                    Text(protocolChoice.hint)
                        .font(.system(size: 22)).foregroundStyle(.white.opacity(0.62))
                    field("名称") {
                        TextField("例如 客厅 NAS 电影", text: $name)
                    }
                    protocolPicker
                    field("服务器地址") {
                        TextField(protocolChoice.urlPlaceholder, text: $url)
                            .keyboardType(.URL)
                    }
                    field("根目录（可选）") {
                        TextField("分享内的相对目录，例如 Movies。留空表示分享根目录", text: $root)
                    }
                    field("用户名（可选）") {
                        TextField("留空表示无认证或来宾", text: $username)
                    }
                    field(isEditing && hasStoredPassword ? "密码（留空保持已保存密码）" : "密码（可选）") {
                        SecureField(isEditing && hasStoredPassword ? "留空保持已保存密码" : "密码", text: $password)
                    }
                    if isEditing && hasStoredPassword {
                        Toggle("清除已保存的密码", isOn: $clearPassword)
                            .padding(.vertical, 6)
                    }
                    Text("密码只保存在星巡服务端的加密数据库中，不会显示在 Apple TV 或同步到其他设备。更新时留空保持原密码。")
                        .font(.system(size: 19)).foregroundStyle(.white.opacity(0.5))
                    if let error {
                        Text(error)
                            .font(.system(size: 23, weight: .medium))
                            .foregroundStyle(Color.cinemaGold)
                    }
                    HStack(spacing: 28) {
                        Button(saving ? "正在保存…" : "保存", action: save)
                            .buttonStyle(CinemaButton(prominent: true))
                            .disabled(saving)
                        Button("取消") { task?.cancel(); onCancel() }
                            .buttonStyle(CinemaButton())
                    }
                    .padding(.top, 14)
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 46)
                .frame(maxWidth: 1180, alignment: .leading)
                .frame(maxWidth: .infinity)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            }
        }
        .onDisappear { task?.cancel() }
    }

    private var protocolPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("协议").font(.system(size: 26, weight: .medium)).foregroundStyle(.secondary)
            HStack(spacing: 16) {
                ForEach(ExternalProtocol.allCases) { item in
                    Button {
                        protocolChoice = item
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: protocolChoice == item ? "checkmark.circle.fill" : "circle")
                            Text(item.title)
                        }
                    }
                    .buttonStyle(ExternalChoiceButtonStyle(selected: protocolChoice == item))
                }
            }
        }
        .padding(.bottom, 8)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder input: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(label).font(.system(size: 25, weight: .medium)).foregroundStyle(.secondary)
            input()
                .font(.system(size: 27))
                .padding(.horizontal, 20)
                .frame(height: 62)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
                .disabled(saving)
        }
    }

    private func save() {
        guard !saving else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { error = "请填写片库名称。"; return }
        guard !trimmedURL.isEmpty else { error = "请填写服务器地址。"; return }
        let payload: String?
        if isEditing && hasStoredPassword {
            payload = clearPassword ? "" : (password.isEmpty ? nil : password)
        } else {
            payload = password.isEmpty ? nil : password
        }
        saving = true
        error = nil
        task = Task {
            do {
                let saved = try await library.saveExternalSource(
                    id: source?.id, name: trimmedName, protocolName: protocolChoice.rawValue,
                    url: trimmedURL,
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    root: root.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: payload)
                guard !Task.isCancelled else { return }
                saving = false
                onSaved(saved)
            } catch {
                guard !Task.isCancelled else { return }
                saving = false
                self.error = ExternalSupport.message(for: error)
            }
        }
    }
}

/// A small pill button matching the Settings row style for secondary actions.
struct ExternalActionButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 23, weight: .semibold))
            .padding(.horizontal, 22)
            .frame(height: 50)
            .foregroundStyle(focused ? Color.cinemaBase : Color.white)
            .background(focused ? Color.white : Color.white.opacity(0.14), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : focused ? 1.05 : 1)
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}

/// Full-width focused card used for the Settings entry that opens this screen.
struct ExternalEntryButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(focused ? Color.cinemaBase : Color.white)
            .background(focused ? Color.white : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(focused ? 0 : 0.12), lineWidth: 1))
            .scaleEffect(focused ? 1.02 : configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.16), value: focused)
    }
}

private struct ExternalChoiceButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 24, weight: .semibold))
            .padding(.horizontal, 24)
            .frame(height: 52)
            .foregroundStyle(focused ? Color.cinemaBase : selected ? Color.cinemaGold : Color.white.opacity(0.85))
            .background(focused ? Color.white : selected ? Color.cinemaGold.opacity(0.18) : Color.white.opacity(0.08),
                        in: Capsule())
            .overlay(Capsule().stroke(selected ? Color.cinemaGold.opacity(0.6) : Color.clear, lineWidth: 1.5))
            .scaleEffect(focused ? 1.05 : configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}
