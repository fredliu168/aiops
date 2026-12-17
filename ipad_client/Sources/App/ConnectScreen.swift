import SwiftUI

struct ConnectScreen: View {
    @Binding var address: String
    let enter: (Workspace) -> Void
    @State private var key = ""
    @State private var allowInvalidCertificate = false
    @State private var error: String?
    @State private var attempt: Task<Void, Never>?
    @FocusState private var focus: Field?
    private enum Field { case address, key }

    var body: some View {
        GeometryReader { available in
            ScrollView {
                VStack(spacing: 12) {
                    VStack(spacing: 5) {
                        Image(desktop: "servers").resizable().scaledToFit().frame(width: 60, height: 60)
                        Text("星巡运维").font(.title2.bold())
                    }
                    .accessibilityElement(children: .combine)

                    VStack(spacing: 0) {
                        input("服务地址", field: .address) {
                            TextField("https://ops.example.com", text: $address)
                                .keyboardType(.URL).textContentType(.URL)
                                .submitLabel(.next).focused($focus, equals: .address)
                                .onSubmit { focus = .key }
                                .accessibilityIdentifier("connection.address")
                        }
                        MacStyle.separator.frame(height: 0.5).padding(.leading, 14)
                        input("连接密钥", field: .key) {
                            SecureField("64 位十六进制密钥", text: $key)
                                .textContentType(.password).keyboardType(.asciiCapable)
                                .focused($focus, equals: .key).submitLabel(.go)
                                .onSubmit(connect)
                                .accessibilityIdentifier("connection.key")
                            if !key.isEmpty {
                                Button { key = "" } label: { Image(systemName: "xmark.circle.fill") }
                                    .foregroundStyle(MacStyle.secondary)
                                    .accessibilityLabel("清除密钥")
                            }
                        }
                        MacStyle.separator.frame(height: 0.5).padding(.leading, 14)
                        Toggle("忽略 HTTPS 证书验证", isOn: $allowInvalidCertificate)
                            .accessibilityIdentifier("connection.ignoreCertificate")
                            .font(.subheadline)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .disabled((try? PadAPI.serverURL(address).scheme) != "https")
                    }
                    .background(MacStyle.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(focus == nil ? MacStyle.separator : Color.accentColor,
                                          lineWidth: focus == nil ? 1 : 2)
                            .allowsHitTesting(false)
                    }
                    .disabled(attempt != nil)
                    if allowInvalidCertificate {
                        Label("仅本次连接跳过验证。无法确认服务器身份，请只在可信网络中使用。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("connection.certificateWarning")
                    } else {
                        Label("密钥仅用于本次连接，不保存在设备上。", systemImage: "lock.fill")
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
        .onChange(of: address) { _, _ in
            allowInvalidCertificate = false
            error = nil
        }
        .onDisappear { attempt?.cancel() }
    }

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
                key = ""
                enter(Workspace(api: nil, initial: .demo))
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

    private func connect() {
        guard attempt == nil else { return }
        focus = nil
        error = nil
        attempt = Task { @MainActor in
            defer { attempt = nil }
            do {
                let api = try PadAPI(address: address, key: key, allowInvalidCertificate: allowInvalidCertificate)
                let initial: HostStatus?
                do {
                    initial = try await api.call(["op": "serverstatus"], as: HostStatus.self)
                } catch PadError.remote {
                    // An authenticated error (e.g. a host without /proc) still proves possession
                    // of the key. Files and the terminal are independent of Linux monitoring.
                    initial = nil
                }
                try Task.checkCancellation()
                key = ""
                address = api.base.absoluteString
                enter(Workspace(api: api, initial: initial))
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
