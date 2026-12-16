import SwiftUI

struct ConnectScreen: View {
    @Binding var address: String
    let enter: (Workspace) -> Void
    @State private var key = ""
    @State private var error: String?
    @State private var attempt: Task<Void, Never>?
    @FocusState private var focus: Field?
    @Environment(\.dynamicTypeSize) private var textSize
    private enum Field { case address, key }

    var body: some View {
        GeometryReader { available in
            let wide = available.size.width >= 880 && !textSize.isAccessibilitySize
            let panelWidth = wide ? min(396, available.size.width * 0.38) : 0
            let panelHeight: CGFloat = wide ? 0 : (available.size.width < 480 ? 132 : 184)
            ScrollView {
                form
                    .padding(available.size.width < 480 ? 24 : 44)
                    .padding(.leading, panelWidth)
                    .padding(.top, panelHeight)
                    .frame(maxWidth: wide ? 940 : 530)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(alignment: .topLeading) {
                        BrandPanel(wide: wide)
                            .frame(width: wide ? panelWidth : nil, height: wide ? nil : panelHeight)
                    }
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 30, y: 10)
                    .padding(available.size.width < 480 ? 12 : 32)
                    .frame(maxWidth: .infinity, minHeight: available.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .onDisappear { attempt?.cancel() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("连接服务器").font(.title.bold())
            VStack(alignment: .leading, spacing: 8) {
                Text("服务地址").font(.subheadline.weight(.medium))
                input("network") {
                    TextField("https://ops.example.com", text: $address)
                        .keyboardType(.URL).textContentType(.URL)
                        .submitLabel(.next).focused($focus, equals: .address)
                        .onSubmit { focus = .key }
                        .accessibilityIdentifier("connection.address")
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("连接密钥").font(.subheadline.weight(.medium))
                input("key") {
                    SecureField("64 位十六进制密钥", text: $key)
                        .textContentType(.password).keyboardType(.asciiCapable)
                        .focused($focus, equals: .key).submitLabel(.go)
                        .onSubmit(connect)
                        .accessibilityIdentifier("connection.key")
                    if !key.isEmpty {
                        Button { key = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .accessibilityLabel("清除密钥")
                    }
                }
                Label("密钥仅用于本次连接，不保存在设备上。", systemImage: "lock.shield")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: connect) {
                HStack {
                    if attempt != nil { ProgressView().tint(.white) }
                    Text(attempt == nil ? "连接" : "正在连接…").fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(attempt != nil)
            .accessibilityIdentifier("connection.submit")

            if let attempt {
                Button("取消连接") { attempt.cancel() }
                    .frame(maxWidth: .infinity)
            } else {
                Button {
                    focus = nil
                    key = ""
                    enter(Workspace(api: nil, initial: .demo))
                } label: {
                    Label("体验离线演示", systemImage: "play.circle")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .accessibilityIdentifier("connection.demo")
            }
        }
    }

    private func input<Content: View>(_ icon: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 22)
            content()
        }
        .padding(.horizontal, 14).frame(minHeight: 54)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .disabled(attempt != nil)
    }

    private func connect() {
        guard attempt == nil else { return }
        focus = nil
        error = nil
        attempt = Task { @MainActor in
            defer { attempt = nil }
            do {
                let api = try PadAPI(address: address, key: key)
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

private struct BrandPanel: View {
    let wide: Bool

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.095, green: 0.15, blue: 0.36),
                                    Color(red: 0.19, green: 0.28, blue: 0.69)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            GeometryReader { geometry in
                let center = CGPoint(x: geometry.size.width * (wide ? 0.50 : 0.83),
                                     y: geometry.size.height * (wide ? 0.40 : 0.5))
                let radius = min(geometry.size.width * 0.35, wide ? 150 : 100)
                ZStack {
                    ForEach(1...4, id: \.self) { index in
                        let diameter = radius * CGFloat(index) * 0.91
                        Circle().stroke(.white.opacity(0.15), lineWidth: 1)
                            .frame(width: diameter, height: diameter)
                            .overlay(alignment: .top) {
                                Circle().fill(index.isMultiple(of: 2) ? Color.mint : Color.white)
                                    .frame(width: 8, height: 8).offset(y: -4)
                            }
                            .rotationEffect(.degrees(Double(index) * 111 + 30))
                    }
                    Image("Brand").resizable().scaledToFit()
                        .frame(width: radius * 0.84, height: radius * 0.84)
                }
                .position(center)
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text("星巡运维").font(.system(size: wide ? 38 : 28, weight: .bold))
                Text("服务器管理与诊断").font(.headline).foregroundStyle(.white.opacity(0.8))
            }
            .foregroundStyle(.white)
            .padding(wide ? 34 : 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: wide ? .bottomLeading : .leading)
        }
        .clipped()
    }
}
