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
    @State private var task: Task<Void, Never>?

    init(initial: Connection?) {
        _draft = State(initialValue: initial ?? Connection())
        _fingerprint = State(initialValue: initial?.fingerprint ?? "")
    }

    var body: some View {
        HStack(spacing: 90) {
            VStack(alignment: .leading, spacing: 26) {
                Brand()
                Spacer()
                Text("影片库设置").font(.system(size: 58, weight: .bold))
                Text("填写星巡服务器的 HTTPS 地址和 64 位连接密钥。可用 iPhone 键盘粘贴。")
                Text("影片目录相对于服务器工作目录，留空将扫描全部子目录。")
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
                        Button(connecting ? "正在连接…" : "连接并扫描", action: save)
                            .buttonStyle(CinemaButton(prominent: true))
                            .disabled(connecting)
                        Button("取消") { task?.cancel(); dismiss() }.buttonStyle(CinemaButton())
                        if library.connection != nil {
                            Button("移除服务器", role: .destructive) { forget = true }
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
        .alert("连接设置", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(error ?? "") }
        .alert("移除这台服务器？", isPresented: $forget) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                task?.cancel()
                do { try library.disconnect(); dismiss() }
                catch { self.error = error.localizedDescription }
            }
        } message: { Text("将清除这台 Apple TV 上的连接信息、片库缓存、收藏、稍后观看和播放记录，服务器文件会保留。") }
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
                try await library.connect(draft)
                if !Task.isCancelled { dismiss() }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
