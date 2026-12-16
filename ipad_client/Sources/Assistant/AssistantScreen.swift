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
            GeometryReader { viewport in
                ScrollViewReader { reader in
                    ScrollView {
                        if turns.isEmpty {
                            introduction
                                .padding()
                                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                        } else {
                            transcript
                        }
                    }
                    .onChange(of: turns.count) { _, _ in reader.scrollTo("bottom") }
                    .onChange(of: partial) { _, _ in reader.scrollTo("bottom") }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.red)
                    .padding(.horizontal, 16)
            }
            composer
        }
        .background(MacStyle.surface)
        .foregroundStyle(MacStyle.text)
        .macWindowToolbar {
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
        VStack(spacing: 9) {
            Image(desktop: "playground").resizable().scaledToFit()
                .frame(width: 68, height: 68).accessibilityHidden(true)
            Text("想检查什么？").font(.title2.weight(.semibold))
            Text(api == nil ? "离线演示使用示例回复，不会连接模型。" :
                 "使用服务端默认模型。发送后，问题和相关的只读诊断数据会提供给该模型。")
                .font(.footnote).foregroundStyle(MacStyle.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                suggestion("检查主机负载和内存", icon: "memorychip", color: .purple)
                MacStyle.separator.frame(height: 1).padding(.leading, 46)
                suggestion("分析系统盘使用情况", icon: "internaldrive", color: .blue)
                MacStyle.separator.frame(height: 1).padding(.leading, 46)
                suggestion("查看备份容器的状态", icon: "shippingbox", color: .cyan)
            }
            .frame(maxWidth: 348)
            .background(MacStyle.canvas, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(MacStyle.separator) }
            .padding(.top, 10)
        }
        .frame(maxWidth: 390)
    }

    private func suggestion(_ prompt: String, icon: String, color: Color) -> some View {
        Button {
            question = prompt
            editing = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(color)
                    .font(.body).frame(width: 20)
                Text(prompt).multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "arrow.up.left")
                    .font(.footnote).foregroundStyle(MacStyle.secondary)
            }
            .font(.subheadline)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(prompt)
    }

    private var transcript: some View {
        VStack(spacing: 18) {
            ForEach(turns) { turn in
                if turn.role == .user {
                    Text(verbatim: turn.text).textSelection(.enabled)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color(red: 0, green: 113 / 255, blue: 227 / 255),
                                    in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16,
                                                               bottomTrailingRadius: 5, topTrailingRadius: 16))
                        .padding(.leading, 28)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    answer(turn.text)
                }
            }
            if request != nil {
                if !partial.isEmpty { answer(partial) }
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).font(.footnote).foregroundStyle(MacStyle.secondary)
                    Spacer()
                }
            }
            Color.clear.frame(height: 1).id("bottom")
        }
        .font(.subheadline).lineSpacing(4)
        .frame(maxWidth: 760).padding(18)
        .frame(maxWidth: .infinity)
    }

    private func answer(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(api == nil ? "示例回复" : "AI 诊断", systemImage: "sparkles")
                .font(.footnote.weight(.semibold)).foregroundStyle(Color.accentColor)
            Text(verbatim: text).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 6) {
            TextField("询问服务器状态…", text: $question, axis: .vertical)
                .font(.subheadline)
                .lineLimit(1...5).focused($editing)
                .padding(.leading, 10).padding(.vertical, 12)
                .disabled(request != nil).accessibilityIdentifier("assistant.question")
            if let request {
                Button { request.cancel() } label: {
                    Label("停止接收", systemImage: "stop.circle.fill")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .tint(MacStyle.text)
            } else {
                Button(action: submit) {
                    Label("发送", systemImage: "arrow.up.circle.fill")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("assistant.send")
            }
        }
        .labelStyle(.iconOnly).font(.title).buttonStyle(.borderless)
        .padding(5)
        .background(MacStyle.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(editing ? Color.accentColor : MacStyle.text.opacity(0.18))
                .allowsHitTesting(false)
        }
        .shadow(color: editing ? Color.accentColor.opacity(0.22) : .black.opacity(0.08),
                radius: editing ? 2 : 4, y: editing ? 0 : 2)
        .frame(maxWidth: 760)
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 14)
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
