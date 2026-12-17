import SwiftUI

struct ConnectScreen: View {
    let connected: [URL]
    let enter: (Workspace) -> Void
    @State private var form = ServerForm()
    @State private var saved: [SavedServer] = []
    @State private var removing: SavedServer?
    @State private var error: String?
    @State private var attempt: Task<Void, Never>?
    @FocusState private var focus: Field?
    private enum Field { case name, address, key }

    var body: some View {
        GeometryReader { available in
            ScrollView {
                VStack(spacing: 12) {
                    header
                    credentials
                    if form.allowInvalidCertificate {
                        Label("仅本次连接跳过验证。无法确认服务器身份，请只在可信网络中使用。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("connection.certificateWarning")
                    } else {
                        Label(storageHint, systemImage: "lock.fill")
                            .font(.footnote).foregroundStyle(MacStyle.secondary)
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.circle.fill")
                            .font(.footnote).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    buttons
                }
                .padding(.horizontal, available.size.width < 425 ? 14 : 32)
                .padding(.vertical, 18)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity, minHeight: available.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(MacStyle.canvas)
        .macWindowToolbar { EmptyView() }
        .onChange(of: form.address) { _, _ in error = nil }
        .onDisappear { attempt?.cancel() }
        .task {
            do { saved = try await ServerStore.shared.list() }
            catch { self.error = error.localizedDescription }
        }
        .alert("移除已保存的服务器？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { server in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { remove(server) }
        } message: { server in
            Text("将从本机钥匙串删除 \(server.menuLabel) 和连接密钥。已连接的会话不受影响。")
        }
    }

    private var storageHint: String {
        if form.remember { return "连接成功后保存到本机钥匙串，同一地址的记录会更新。" }
        if form.selected != nil { return "本次不更新已保存的记录。" }
        return "密钥仅用于本次连接，不保存在设备上。"
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(desktop: "servers").resizable().scaledToFit().frame(width: 44, height: 44)
            Text("星巡运维").font(.title3.bold()).fixedSize()
            if !saved.isEmpty {
                Spacer(minLength: 0)
                Menu {
                    Button("新服务器", systemImage: "plus") {
                        form = ServerForm()
                        error = nil
                    }
                    Section("已保存的服务器") {
                        ForEach(saved) { server in
                            Button {
                                focus = nil
                                error = nil
                                form.select(server)
                            } label: {
                                Text(verbatim: server.menuLabel)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(form.selected?.title ?? "已保存 (\(saved.count))")
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                    }
                    .font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("connection.saved")
                if let selected = form.selected {
                    Button("移除已保存的服务器", systemImage: "trash", role: .destructive) {
                        removing = selected
                    }
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .accessibilityIdentifier("connection.remove")
                }
            }
        }
        .disabled(attempt != nil)
    }

    private var credentials: some View {
        VStack(spacing: 0) {
            input("服务器名", field: .name) {
                TextField("可选，例如生产环境", text: $form.name)
                    .submitLabel(.next).focused($focus, equals: .name)
                    .onSubmit { focus = .address }
                    .accessibilityIdentifier("connection.name")
            }
            separator
            input("服务地址", field: .address) {
                TextField("https://ops.example.com", text: $form.address)
                    .keyboardType(.URL).textContentType(.URL)
                    .submitLabel(.next).focused($focus, equals: .address)
                    .onSubmit { focus = .key }
                    .accessibilityIdentifier("connection.address")
            }
            separator
            input("连接密钥", field: .key) {
                SecureField(form.selected == nil ? "64 位十六进制密钥" : "使用已保存的密钥，输入可替换", text: $form.key)
                    .textContentType(.password).keyboardType(.asciiCapable)
                    .focused($focus, equals: .key).submitLabel(.go)
                    .onSubmit(connect)
                    .accessibilityIdentifier("connection.key")
                if !form.key.isEmpty {
                    Button { form.key = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .foregroundStyle(MacStyle.secondary)
                        .accessibilityLabel("清除密钥")
                }
            }
            separator
            Toggle("保存服务器和密钥", isOn: $form.remember)
                .accessibilityIdentifier("connection.remember")
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
            separator
            Toggle("忽略 HTTPS 证书验证", isOn: $form.allowInvalidCertificate)
                .accessibilityIdentifier("connection.ignoreCertificate")
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .disabled((try? PadAPI.serverURL(form.address).scheme) != "https")
        }
        .font(.subheadline)
        .background(MacStyle.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(focus == nil ? MacStyle.separator : Color.accentColor,
                              lineWidth: focus == nil ? 1 : 2)
                .allowsHitTesting(false)
        }
        .disabled(attempt != nil)
    }

    private var separator: some View { MacStyle.separator.frame(height: 0.5).padding(.leading, 14) }

    private func input<Content: View>(_ title: String, field: Field,
                                      @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.subheadline.weight(.medium)).fixedSize()
                .onTapGesture { focus = field }
            content()
        }
        .padding(.horizontal, 14).frame(minHeight: 48)
        .font(.callout).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack { secondaryButton; Spacer(minLength: 14); connectButton }
            VStack { connectButton; secondaryButton }
        }
        .padding(.top, 4)
        .font(.subheadline.weight(.medium))
    }

    @ViewBuilder private var secondaryButton: some View {
        if let attempt {
            Button("取消连接") { attempt.cancel() }.buttonStyle(.bordered)
        } else {
            Button {
                focus = nil
                form = ServerForm()
                enter(Workspace(api: nil, initial: .demo, name: ""))
            } label: {
                Label("体验离线演示", systemImage: "play.circle")
                    .fixedSize().frame(minHeight: 44)
            }
            .foregroundStyle(Color.accentColor)
            .accessibilityIdentifier("connection.demo")
        }
    }

    private var connectButton: some View {
        Button(action: connect) {
            HStack {
                if attempt != nil { ProgressView().controlSize(.small).tint(.white) }
                Text(attempt == nil ? "连接" : "正在连接…").fixedSize()
            }
            .frame(minWidth: 95, minHeight: 24)
        }
        .buttonStyle(.borderedProminent)
        .foregroundStyle(.white)
        .buttonBorderShape(.roundedRectangle(radius: 8))
        .disabled(attempt != nil)
        .accessibilityIdentifier("connection.submit")
    }

    private func remove(_ server: SavedServer) {
        attempt = Task { @MainActor in
            defer { attempt = nil }
            do {
                try await ServerStore.shared.remove(server)
                saved.removeAll { $0 == server }
                form = ServerForm()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func connect() {
        guard attempt == nil else { return }
        focus = nil
        error = nil
        let input = form
        attempt = Task { @MainActor in
            defer { attempt = nil }
            do {
                let base = try PadAPI.serverURL(input.address)
                if connected.contains(base) {
                    error = "此服务器已连接，请从顶栏切换。要更新密钥，请先断开该服务器。"
                    return
                }
                let key = try await input.credential(from: .shared)
                let api = try PadAPI(address: input.address, key: key,
                                     allowInvalidCertificate: input.allowInvalidCertificate)
                let initial: HostStatus?
                do {
                    initial = try await api.call(["op": "serverstatus"], as: HostStatus.self)
                } catch PadError.remote {
                    // An authenticated error (e.g. a host without /proc) still proves possession
                    // of the key. Files and the terminal are independent of Linux monitoring.
                    initial = nil
                }
                try Task.checkCancellation()
                let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if input.remember {
                    try await ServerStore.shared.save(SavedServer(address: base.absoluteString, name: name), key: key)
                    try Task.checkCancellation()
                }
                form = ServerForm()
                enter(Workspace(api: api, initial: initial, name: name))
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
