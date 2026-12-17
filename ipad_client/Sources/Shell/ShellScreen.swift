import SwiftUI

struct ShellResult: Decodable {
    let cwd: String
    let stdout: String
    let stderr: String
    let code: Int?
    let timedOut: Bool

    enum CodingKeys: String, CodingKey {
        case cwd, stdout, stderr, code
        case timedOut = "timed_out"
    }

    var status: String {
        if timedOut { return "命令超时" }
        return code.map { "退出码 \($0)" } ?? "进程被信号终止"
    }

    static func example(_ command: String, in cwd: String?) -> ShellResult {
        var path = cwd ?? "/home/demo"
        var output = ""
        var error = ""
        switch command {
        case "pwd": output = path
        case "ls -lah": output = path == "/tmp" ? "total 0" : "drwxr-xr-x  3 demo  demo  4.0K  logs\n-rw-r--r--  1 demo  demo  1.2K  README.md"
        case "cd /tmp": path = "/tmp"
        case "cd", "cd ~": path = "/home/demo"
        case "uptime": output = "up 21 days, 11:20,  1 user,  load average: 0.42, 0.66, 0.51"
        case "df -h": output = "Filesystem   Size  Used  Avail  Use%  Mounted on\n/dev/vda1    100G   32G    68G   32%  /"
        case "hostname": output = "edge-shanghai-01"
        default: error = "演示模式仅支持下方的示例命令。"
        }
        return ShellResult(cwd: path, stdout: output, stderr: error, code: error.isEmpty ? 0 : 1, timedOut: false)
    }
}

struct ShellHistory {
    struct Entry: Identifiable {
        let id = UUID()
        let command: String
        let result: ShellResult

        var byteCount: Int { command.utf8.count + result.stdout.utf8.count + result.stderr.utf8.count }
    }

    private(set) var entries: [Entry] = []
    var cwd: String?

    func execute(_ command: String, api: PadAPI?) async throws -> ShellResult {
        guard let api else { return .example(command, in: cwd) }
        var request = ["op": "shell", "command": command]
        request["cwd"] = cwd
        return try await api.call(request, as: ShellResult.self)
    }

    mutating func append(_ command: String, result: ShellResult) {
        cwd = result.cwd
        entries.append(Entry(command: command, result: result))
        var bytes = entries.reduce(0) { $0 + $1.byteCount }
        while entries.count > 1 && (entries.count > 40 || bytes > 8 * 1024 * 1024) {
            bytes -= entries.removeFirst().byteCount
        }
    }

    mutating func clear() { entries.removeAll() }
}

// Match the desktop terminal even when the surrounding window is in light mode.
enum TerminalPalette {
    static let background = Color(white: 30 / 255)
    static let bar = Color(red: 37 / 255, green: 38 / 255, blue: 43 / 255)
    static let field = Color(red: 41 / 255, green: 43 / 255, blue: 49 / 255)
    static let line = Color(red: 52 / 255, green: 54 / 255, blue: 61 / 255)
    static let text = Color(red: 216 / 255, green: 222 / 255, blue: 233 / 255)
    static let secondary = Color(red: 162 / 255, green: 169 / 255, blue: 185 / 255)
    static let green = Color(red: 122 / 255, green: 203 / 255, blue: 145 / 255)
    static let red = Color(red: 237 / 255, green: 170 / 255, blue: 170 / 255)
}

// Keep the desktop-sized keycaps inside a larger touch target.
struct TerminalKeyStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.monospaced())
            .foregroundStyle(TerminalPalette.text)
            .padding(.horizontal, 10)
            .frame(minWidth: 42, minHeight: 29)
            .background(.white.opacity(configuration.isPressed ? 0.21 : 0.075),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.09)) }
            .opacity(enabled ? 1 : 0.45)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

struct ShellScreen: View {
    let api: PadAPI?
    var active = true
    @State private var history = ShellHistory()
    @State private var draft = ""
    @State private var pending: String?
    @State private var error: String?
    @State private var terminalID: UUID?
    @FocusState private var editing: Bool

    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private let samples = ["pwd", "uptime", "df -h", "hostname", "ls -lah", "cd /tmp"]

    var body: some View {
        Group {
            if let terminalID, let api {
                TerminalPane(api: api, close: { self.terminalID = nil }, reconnect: { self.terminalID = UUID() })
                    .id(terminalID)
            } else {
                VStack(spacing: 0) {
                    header
                    outputPanel
                    commandBar
                }
            }
        }
        .background(TerminalPalette.background)
        .foregroundStyle(TerminalPalette.text)
        .environment(\.colorScheme, .dark)
        .macWindowToolbar {
            if terminalID == nil { historyMenu }
        }
        .task(id: pending) {
            guard let command = pending else { return }
            defer { pending = nil }
            do {
                let result = try await history.execute(command, api: api)
                try Task.checkCancellation()
                history.append(command, result: result)
                draft = ""
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
        .alert("无法获取命令结果", isPresented: Binding(get: { active && error != nil }, set: { if !$0 { error = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("\(error ?? "")\n请确认服务器状态后再决定是否重试。")
        }
    }

    private var historyMenu: some View {
        Menu {
            Button("返回主目录", systemImage: "house") { history.cwd = nil }
                .disabled(history.cwd == nil)
            Button("清空记录", systemImage: "trash", role: .destructive) { history.clear() }
                .disabled(history.entries.isEmpty)
            Section("填入历史命令") {
                ForEach(history.entries.reversed()) { entry in
                    Button { draft = entry.command } label: { Text(verbatim: entry.command) }
                }
            }
        } label: {
            Label("命令历史", systemImage: "clock.arrow.circlepath")
        }
        .disabled(pending != nil)
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "folder.fill").foregroundStyle(Color.blue)
            Text(history.cwd ?? "主目录").font(.footnote.monospaced())
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if api != nil {
                Button {
                    editing = false
                    terminalID = UUID()
                } label: {
                    Label("连接终端", systemImage: "terminal")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).tint(TerminalPalette.text)
                .disabled(pending != nil).layoutPriority(1)
            } else {
                Label("离线演示", systemImage: "wifi.slash").foregroundStyle(TerminalPalette.secondary)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 14).frame(minHeight: 44)
        .background(TerminalPalette.bar)
        .overlay(alignment: .bottom) { TerminalPalette.line.frame(height: 1) }
    }

    private var outputPanel: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if history.entries.isEmpty {
                        Label("单次命令", systemImage: "terminal")
                            .font(.subheadline.weight(.semibold))
                        Text(api == nil
                             ? "选择下方的示例并点执行。演示不会连接服务器。"
                             : "每次使用独立的 Shell，保留工作目录。使用交互式程序时请连接终端。")
                            .font(.footnote).foregroundStyle(TerminalPalette.secondary)
                    }
                    ForEach(history.entries) { entry in
                        commandOutput(entry).id(entry.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: history.entries.last?.id) { _, latest in
                if let latest { proxy.scrollTo(latest, anchor: .top) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commandOutput(_ entry: ShellHistory.Entry) -> some View {
        let result = entry.result
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(verbatim: "$ " + entry.command)
                    .fontWeight(.semibold).foregroundStyle(TerminalPalette.green)
                    .textSelection(.enabled)
                Spacer()
                Button("填入命令", systemImage: "arrow.uturn.backward") { draft = entry.command }
                    .disabled(pending != nil)
                Button("复制输出", systemImage: "doc.on.doc") {
                    let output = result.stdout + result.stderr
                    UIPasteboard.general.setItems([["public.utf8-plain-text": output]], options: [.localOnly: true])
                }
                .disabled(result.stdout.isEmpty && result.stderr.isEmpty)
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).tint(TerminalPalette.secondary)
            output(result.stdout)
            output(result.stderr).foregroundStyle(TerminalPalette.red)
            Text(result.status)
                .font(.caption.monospacedDigit())
                .foregroundStyle(result.code == 0 && !result.timedOut ? TerminalPalette.secondary : .orange)
        }
        .font(.subheadline.monospaced())
        .lineSpacing(3)
    }

    @ViewBuilder
    private func output(_ text: String) -> some View {
        if !text.isEmpty {
            // Avoid laying out multiple megabytes of text in the scroll view.
            Text(verbatim: String(text.prefix(32_768))).textSelection(.enabled)
            if text.dropFirst(32_768).first != nil {
                Text("长输出已折叠，可复制完整结果。").font(.caption)
            }
        }
    }

    private var commandBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("$").bold().foregroundStyle(TerminalPalette.green).accessibilityHidden(true)
                TextField("输入命令", text: $draft, axis: .vertical)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .focused($editing).lineLimit(1...4)
                    .padding(.vertical, 10)
                    .accessibilityIdentifier("shell.command")
                if pending != nil {
                    ProgressView().controlSize(.small).frame(width: 44)
                } else {
                    Button {
                        guard !empty, pending == nil else { return }
                        editing = false
                        pending = draft
                    } label: {
                        Label("执行", systemImage: "return")
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless).layoutPriority(1)
                    .accessibilityIdentifier("shell.execute")
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(empty)
                }
            }
            .font(.subheadline.monospaced())
            .padding(.horizontal, 12)
            .background(TerminalPalette.field, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(editing ? Color.accentColor : .white.opacity(0.14), lineWidth: editing ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .padding(10)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(samples, id: \.self) { command in
                        Button(command) { draft = command }
                    }
                }
                .buttonStyle(TerminalKeyStyle()).padding(.horizontal, 10)
            }
            .background(TerminalPalette.bar)
            .overlay(alignment: .top) { TerminalPalette.line.frame(height: 1) }
        }
        .disabled(pending != nil)
    }
}
