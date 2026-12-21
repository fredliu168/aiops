import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @AppStorage("cinema.autoSkip") private var autoSkip = true
    @State private var draft: Connection
    @State private var fingerprint: String
    @State private var error: String?
    @State private var connecting = false
    @State private var forget = false
    @State private var pendingRemoval: Connection?
    @State private var originalNamespace: String?
    @State private var externalOpen = false
    @State private var task: Task<Void, Never>?

    init(initial: Connection?) {
        _draft = State(initialValue: initial ?? Connection())
        _fingerprint = State(initialValue: initial?.fingerprint ?? "")
        _originalNamespace = State(initialValue: initial?.namespace)
    }

    var body: some View {
        HStack(spacing: 90) {
            VStack(alignment: .leading, spacing: 26) {
                Brand()
                Spacer()
                Text("影片库设置").font(.system(size: 58, weight: .bold))
                Text("填写星巡服务器的 HTTPS 地址和 64 位连接密钥。可用 iPhone 键盘粘贴。")
                Text("影片目录相对于服务器工作目录，留空将扫描全部子目录。")
                Text("SMB / WebDAV 片库由星巡服务端网关读取，无需在 Apple TV 上安装额外客户端。")
                Spacer()
                Image("TMDB").resizable().scaledToFit().frame(width: 190)
                Text("选填 TMDB 读访问令牌后，通过片名、类型、年份和 TMDB 编号补充海报、评分与演职员。")
                Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                    .font(.system(size: 23)).opacity(0.7)
            }
            .frame(width: 560, alignment: .leading)
            .font(.system(size: 28)).foregroundStyle(.white.opacity(0.83))
            .padding(.vertical, 56)
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    externalLibraryEntry
                    Divider().overlay(.white.opacity(0.16))
                    if !library.connections.isEmpty {
                        connectedLibraries
                        Divider().overlay(.white.opacity(0.16))
                    }
                    field("服务器地址") {
                        TextField("https://media.example.com", text: $draft.address)
                            .keyboardType(.URL)
                    }
                    field("连接密钥") { SecureField("64 位十六进制密钥", text: $draft.key) }
                    field("影片目录") { TextField("例如 Movies（可选）", text: $draft.folder) }
                    field("在线匹配") { SecureField("TMDB API Read Access Token（可选）", text: $draft.tmdbToken) }
                    field("服务器证书指纹（可选）") {
                        TextField("SHA-256，留空使用系统验证", text: $fingerprint)
                    }
                    Toggle("自动跳过已标记的片头片尾", isOn: $autoSkip)
                        .padding(.vertical, 10)
                    HStack(spacing: 30) {
                        Button(connecting ? "正在连接…" : primaryLabel, action: save)
                            .buttonStyle(CinemaButton(prominent: true))
                            .disabled(connecting)
                        Button("取消") { task?.cancel(); dismiss() }.buttonStyle(CinemaButton())
                        if !library.connections.isEmpty {
                            Button("移除全部片库", role: .destructive) {
                                pendingRemoval = nil
                                forget = true
                            }
                                .buttonStyle(CinemaButton()).disabled(connecting)
                        }
                    }
                    .padding(.top, 32)
                }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 40).padding(.vertical, 70)
            }
        }
        .padding(.horizontal, 28)
        .background(Color.cinemaBase.ignoresSafeArea())
        .onDisappear { task?.cancel() }
        .fullScreenCover(isPresented: $externalOpen) {
            ExternalSourcesView().environmentObject(library)
        }
        .alert("连接设置", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(error ?? "") }
        .alert("移除片库？", isPresented: $forget) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                task?.cancel()
                if let pendingRemoval {
                    library.removeConnection(pendingRemoval)
                    self.pendingRemoval = nil
                    if library.connections.isEmpty { dismiss() }
                    else if originalNamespace == pendingRemoval.namespace { beginAdding() }
                } else {
                    do { try library.disconnect(); dismiss() }
                    catch { self.error = error.localizedDescription }
                }
            }
        } message: {
            Text(pendingRemoval == nil
                ? "将清除这台 Apple TV 上的全部连接信息、片库缓存和本机档案选择，NAS 上的文件和已同步的观影记录会保留。"
                : "将移除这个片库的连接信息和本机缓存，其他片库不受影响。NAS 上的文件和已同步的观影记录会保留。")
        }
    }

    private var primaryLabel: String {
        if library.connections.isEmpty { return "连接并扫描" }
        return originalNamespace == nil ? "添加片库并扫描" : "保存并重新扫描"
    }

    private var externalLibraryEntry: some View {
        Button {
            externalOpen = true
        } label: {
            HStack(spacing: 16) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.system(size: 30))
                VStack(alignment: .leading, spacing: 4) {
                    Text("SMB / WebDAV 片库")
                        .font(.system(size: 27, weight: .semibold))
                    Text(library.externalSources.isEmpty
                        ? "接入 NAS 上的 SMB 共享或 WebDAV 目录"
                        : "已配置 \(library.externalSources.count) 个外部片库")
                        .font(.system(size: 18)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Text("\(library.externalSources.count)")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(Color.cinemaGold.opacity(0.22), in: Capsule())
                Image(systemName: "chevron.right").font(.system(size: 22, weight: .semibold))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(ExternalEntryButtonStyle())
    }

    private var connectedLibraries: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("已连接的片库").font(.system(size: 26, weight: .medium)).foregroundStyle(.secondary)
            ForEach(library.connections, id: \.namespace) { item in
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.displayName).font(.system(size: 25, weight: .semibold))
                        Text(item.address).font(.system(size: 18)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button("编辑") {
                        draft = item
                        fingerprint = item.fingerprint
                        originalNamespace = item.namespace
                        error = nil
                    }
                    .buttonStyle(SettingRowButtonStyle())
                    Button("移除") {
                        pendingRemoval = item
                        forget = true
                    }
                    .buttonStyle(SettingRowButtonStyle())
                }
                .padding(.vertical, 6)
            }
            Button("添加另一台服务器", action: beginAdding)
                .buttonStyle(SettingRowButtonStyle())
        }
    }

    private func beginAdding() {
        task?.cancel()
        draft = Connection()
        fingerprint = ""
        originalNamespace = nil
        error = nil
        connecting = false
    }

    private func field<Content: View>(_ name: String, @ViewBuilder input: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(name).font(.system(size: 26, weight: .medium)).foregroundStyle(.secondary)
            input().disabled(connecting)
        }
        .padding(.bottom, 8)
    }

    private func save() {
        guard !connecting else { return }
        connecting = true
        task = Task {
            defer { connecting = false }
            do {
                try draft.setFingerprint(fingerprint)
                try await library.connect(draft, replacing: originalNamespace)
                if !Task.isCancelled { dismiss() }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct SettingRowButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 23, weight: .semibold))
            .padding(.horizontal, 22)
            .frame(height: 48)
            .foregroundStyle(focused ? Color.cinemaBase : Color.white)
            .background(focused ? Color.white : Color.white.opacity(0.14), in: Capsule())
            .scaleEffect(focused ? 1.05 : configuration.isPressed ? 0.97 : 1)
    }
}
