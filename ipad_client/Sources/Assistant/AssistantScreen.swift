import SwiftUI

struct AssistantScreen: View {
    let api: PadAPI?
    @State private var turns: [ChatTurn] = []
    @State private var question = ""
    @State private var partial = ""
    @State private var status = ""
    @State private var error: String?
    @State private var request: Task<Void, Never>?
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 22) {
                        if turns.isEmpty { introduction }
                        ForEach(turns) { turn in
                            message(turn.text, user: turn.role == .user)
                        }
                        if request != nil {
                            if !partial.isEmpty { message(partial, user: false) }
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(status).font(.callout).foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red).font(.callout)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: 760).padding(20)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: turns.count) { _, _ in reader.scrollTo("bottom") }
                .onChange(of: partial) { _, _ in reader.scrollTo("bottom") }
                .scrollDismissesKeyboard(.interactively)
            }
            composer
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .toolbar {
            Button("新对话", systemImage: "square.and.pencil") {
                turns.removeAll()
                question = ""
                error = nil
            }
            .disabled(request != nil || (turns.isEmpty && error == nil && question.isEmpty))
        }
        .onDisappear { request?.cancel() }
    }

    private var introduction: some View {
        VStack(spacing: 14) {
            Image(systemName: "sparkles").font(.system(size: 40)).foregroundStyle(Color.accentColor)
            Text("想检查什么？").font(.title.bold())
            Text(api == nil ? "离线演示使用示例回复，不会连接模型。" :
                 "使用服务端默认模型。发送后，问题和相关的只读诊断数据会提供给该模型。")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) {
                suggestion("检查主机负载和内存", icon: "memorychip")
                suggestion("分析系统盘使用情况", icon: "internaldrive")
                suggestion("查看备份容器的状态", icon: "shippingbox")
            }
            .padding(.top, 12)
        }
        .frame(maxWidth: 450)
        .padding(.top, 46)
    }

    private func suggestion(_ prompt: String, icon: String) -> some View {
        Button {
            question = prompt
            editing = true
        } label: {
            HStack {
                Label(prompt, systemImage: icon)
                Spacer()
                Image(systemName: "arrow.down.left")
            }
            .padding().background(Color(uiColor: .secondarySystemGroupedBackground),
                                  in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func message(_ text: String, user: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !user {
                Label(api == nil ? "示例回复" : "AI 诊断", systemImage: "sparkles")
                    .font(.subheadline.bold()).foregroundStyle(Color.accentColor)
            }
            Text(verbatim: text).textSelection(.enabled).lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .background(user ? Color.accentColor.opacity(0.13) : Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
    }

    private var composer: some View {
        HStack(alignment: .bottom) {
            TextField("询问服务器状态…", text: $question, axis: .vertical)
                .lineLimit(1...5).focused($editing)
                .padding(.leading, 10).padding(.vertical, 11)
                .disabled(request != nil).accessibilityIdentifier("assistant.question")
            if let request {
                Button("停止接收", systemImage: "stop.circle.fill") { request.cancel() }
                    .labelStyle(.iconOnly).font(.largeTitle).frame(width: 44, height: 44)
            } else {
                Button("发送", systemImage: "arrow.up.circle.fill", action: submit)
                    .labelStyle(.iconOnly).font(.largeTitle).frame(width: 44, height: 44)
                    .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityIdentifier("assistant.send")
            }
        }
        .padding(8)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .frame(maxWidth: 760).padding([.horizontal, .bottom])
    }

    private func submit() {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request == nil, !text.isEmpty else { return }
        turns.append(ChatTurn(role: .user, text: text))
        question = ""
        error = nil
        status = "正在诊断…"
        editing = false
        request = Task { @MainActor in
            defer { partial = ""; request = nil }
            do {
                let answer: String
                if let api {
                    answer = try await api.diagnose(turns) { event in
                        switch event.type {
                        case "begin": partial = ""; status = "正在诊断…"
                        case "tool": status = "正在查询 \(event.name ?? "主机状态")…"
                        case "delta": partial += event.text ?? ""; status = "正在回复…"
                        default: break
                        }
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(320))
                    if text.contains("磁盘") || text.contains("系统盘") {
                        answer = "系统盘已用 32 GiB，剩余 68 GiB，使用率为 32%。"
                    } else if text.contains("容器") {
                        answer = "backup 最近一次任务正常退出，退出码为 0。可在「文件」的 logs 目录查看备份日志。"
                    } else {
                        answer = "主机已运行 21 天，内存已用 5 GiB，剩余 3 GiB。可在「服务器概览」查看近几分钟的负载趋势。"
                    }
                }
                try Task.checkCancellation()
                turns.append(ChatTurn(role: .assistant, text: answer))
                if turns.count > 48 { turns.removeFirst(2) }
            } catch {
                turns.removeLast()
                question = text
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}
