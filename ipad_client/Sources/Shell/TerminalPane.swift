import SwiftUI
import WebKit

@MainActor
final class TerminalController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    enum Phase: Equatable {
        case connecting, active, ended(String)
    }

    @Published private(set) var phase = Phase.connecting
    @Published private(set) var ready = false
    @Published private(set) var columns = 80
    @Published private(set) var rows = 24

    private weak var web: WKWebView?
    private let (input, sender) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(128))

    func makeView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(self, name: "terminal")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isOpaque = false
        web = view
        if let url = Bundle.main.url(forResource: "Terminal", withExtension: "html") {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            Task { end(TerminalFailure.renderer.localizedDescription) }
        }
        return view
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let local = Bundle.main.url(forResource: "Terminal", withExtension: "html")
        let allowed = local != nil && action.request.url == local && action.targetFrame?.isMainFrame == true
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("fitTerminal()") { _, error in
            if error != nil { self.end(TerminalFailure.renderer.localizedDescription) }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        end(TerminalFailure.renderer.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        end(TerminalFailure.renderer.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        end(TerminalFailure.renderer.localizedDescription)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        if let text = body["input"] as? String {
            send(text)
        } else if let width = body["columns"] as? Int, let height = body["rows"] as? Int {
            if ready && (columns != width || rows != height) {
                enqueue(TerminalConnection.size(columns: width, rows: height))
            }
            columns = width
            rows = height
            if phase == .connecting { ready = true }
        }
    }

    func run(api: PadAPI) async {
        guard ready, phase == .connecting else { return }
        do {
            let code = try await TerminalConnection.run(
                api: api, columns: columns, rows: rows, input: input,
                connected: { if self.ready { self.phase = .active } },
                output: write
            )
            end(code.map { "会话已结束，退出码 \($0)" } ?? "会话已结束")
        } catch {
            guard !Task.isCancelled else { return }
            end(error.localizedDescription)
        }
    }

    private func end(_ message: String) {
        if case .ended = phase { return }
        phase = .ended(message)
        ready = false
        sender.finish()
        web?.endEditing(true)
    }

    func write(_ bytes: Data) async throws {
        guard let web else { throw TerminalFailure.renderer }
        do {
            _ = try await web.callAsyncJavaScript(
                "return await writeBytes(encoded)", arguments: ["encoded": bytes.base64EncodedString()],
                in: nil, contentWorld: .page
            )
        } catch { throw TerminalFailure.renderer }
    }

    private func enqueue(_ message: Data) {
        if case .dropped = sender.yield(message) { end(TerminalFailure.busy.localizedDescription) }
    }

    func send(_ text: String) {
        guard phase == .active else { return }
        let bytes = Data(text.utf8)
        for offset in stride(from: 0, to: bytes.count, by: 8192) {
            enqueue(Data([1]) + bytes[offset..<min(bytes.endIndex, offset + 8192)])
        }
    }

    func paste(_ text: String) {
        guard phase == .active else { return }
        web?.callAsyncJavaScript("term.paste(text)", arguments: ["text": text], in: nil,
                                 in: .page, completionHandler: nil)
    }

    func copy() {
        web?.evaluateJavaScript("selectedText()") { result, _ in
            if let text = result as? String, !text.isEmpty {
                UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
            }
        }
    }
}

private struct TerminalDisplay: UIViewRepresentable {
    let controller: TerminalController
    func makeUIView(context: Context) -> WKWebView { controller.makeView() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: ()) {
        uiView.navigationDelegate = nil
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "terminal")
        uiView.stopLoading()
    }
}

struct TerminalPane: View {
    let api: PadAPI
    let close: () -> Void
    let reconnect: () -> Void
    @StateObject private var controller = TerminalController()
    @State private var showConfirmation = false

    private let keys = [
        ("Ctrl C", "\u{03}"), ("Tab", "\t"), ("Esc", "\u{1b}"),
        ("←", "\u{1b}[D"), ("↑", "\u{1b}[A"), ("↓", "\u{1b}[B"), ("→", "\u{1b}[C"),
        ("退格", "\u{7f}"), ("回车", "\r"), ("Ctrl D", "\u{04}")
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                switch controller.phase {
                case .connecting:
                    ProgressView().controlSize(.small)
                    Text("正在连接终端…")
                    Spacer()
                    Button("取消", action: close)
                case .active:
                    Circle().fill(TerminalPalette.green).frame(width: 8, height: 8)
                    Text("已连接")
                    Text("\(controller.columns) × \(controller.rows)")
                        .font(.footnote.monospaced()).foregroundStyle(TerminalPalette.secondary)
                    Spacer()
                    Button("断开", systemImage: "stop.circle", role: .destructive) { showConfirmation = true }
                        .tint(TerminalPalette.red)
                case .ended(let message):
                    Text(message).foregroundStyle(TerminalPalette.secondary)
                    Spacer()
                    Button("重新连接", action: reconnect).layoutPriority(1)
                    Button("返回", action: close).layoutPriority(1)
                }
            }
            .font(.footnote)
            .buttonStyle(.borderless)
            .padding(.horizontal, 14).frame(minHeight: 44)
            .background(TerminalPalette.bar)
            .overlay(alignment: .bottom) { TerminalPalette.line.frame(height: 1) }
            .fixedSize(horizontal: false, vertical: true)

            TerminalDisplay(controller: controller)
                .background(TerminalPalette.background)
                .allowsHitTesting(controller.phase != .connecting)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    Button("复制", systemImage: "doc.on.doc", action: controller.copy)
                        .accessibilityHint("复制选中的文本或当前屏幕的内容")
                    Divider().frame(height: 18)
                    Group {
                        ForEach(keys, id: \.0) { title, value in
                            Button(title) { controller.send(value) }
                        }
                        PasteButton(payloadType: String.self) {
                            if let text = $0.first { controller.paste(text) }
                        }
                    }
                    .disabled(controller.phase != .active)
                }
                .buttonStyle(TerminalKeyStyle())
                .padding(.horizontal, 10)
            }
            .background(TerminalPalette.bar)
            .overlay(alignment: .top) { TerminalPalette.line.frame(height: 1) }
        }
        .alert("断开交互终端？", isPresented: $showConfirmation) {
            Button("断开", role: .destructive, action: close)
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前 Shell 会话将结束，正在运行的程序可能被中断。")
        }
        .task(id: controller.ready) { await controller.run(api: api) }
    }
}
