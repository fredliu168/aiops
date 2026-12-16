import SwiftUI
import UniformTypeIdentifiers

struct FilesScreen: View {
    let api: PadAPI?
    var active = true
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var folder: [String] = []
    @State private var entries: [WorkspaceFile] = []
    @State private var next: String?
    @State private var selected: WorkspaceFile?
    @State private var query = ""
    @State private var loading = true
    @State private var directoryFailed = false
    @State private var refreshID = UUID()
    @State private var error: String?

    @State private var importing = false
    @State private var download: WorkspaceDownload?
    @State private var transfer: Task<Void, Never>?
    @State private var transferLabel = ""
    @State private var fraction: Double = 0
    @State private var uploaded: String?

    private var files: WorkspaceFiles { WorkspaceFiles(api: api) }
    private var filtered: [WorkspaceFile] {
        query.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        GeometryReader { geometry in
            let split = geometry.size.width >= 680 && !textSize.isAccessibilitySize
            HStack(spacing: 0) {
                if split || selected == nil {
                    browser
                        .frame(width: split ? min(400, max(290, geometry.size.width * 0.42)) : nil)
                }
                if split { Divider() }
                if let selected {
                    FileDetail(files: files, file: selected, folder: folder, split: split) {
                        self.selected = nil
                    } save: {
                        startTransfer(.download(selected))
                    }
                    .id(selected.id)
                } else if split {
                    ContentUnavailableView("选择文件", systemImage: "doc.text.magnifyingglass",
                                           description: Text("在列表中选择文件，查看内容和权限。"))
                }
            }
            .disabled(transfer != nil)
            .task(id: refreshID) { await loadPage(selectExample: split) }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .safeAreaInset(edge: .bottom) { transferStatus }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if api != nil {
                    Button("上传文件", systemImage: "square.and.arrow.up") { importing = true }
                        .disabled(loading || directoryFailed || transfer != nil)
                }
                Button("刷新目录", systemImage: "arrow.clockwise") { open(folder) }
                    .disabled(loading || transfer != nil)
            }
        }
        .onDisappear { transfer?.cancel() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                guard !entries.contains(where: { $0.id == Data(url.lastPathComponent.utf8) }) else {
                    throw WorkspaceError("此目录已有同名文件，请在 iPad 上重命名后再上传。")
                }
                startTransfer(.upload(url))
            } catch {
                self.error = error.localizedDescription
            }
        }
        .sheet(item: Binding(get: { active ? download : nil }, set: { download = $0 })) {
            FileSavePicker(file: $0)
        }
        .alert("文件操作失败", isPresented: Binding(get: { active && error != nil }, set: { if !$0 { error = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack {
                if !folder.isEmpty {
                    Button("上一级", systemImage: "chevron.left") { open(Array(folder.dropLast())) }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 36, minHeight: 44)
                }
                Menu {
                    ForEach(0...folder.count, id: \.self) { index in
                        Button(index == 0 ? "工作目录" : folder[index - 1]) {
                            open(Array(folder.prefix(index)))
                        }
                    }
                } label: {
                    HStack {
                        Text(folder.last ?? "工作目录").lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down.circle.fill").font(.caption)
                    }
                    .font(.headline)
                }
                Spacer()
                if loading { ProgressView() }
                else {
                    Text("\(filtered.count)\(next == nil ? "" : "+") 项")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            HStack {
                Image(systemName: "magnifyingglass")
                TextField(next == nil ? "搜索当前目录" : "搜索已载入的项目", text: $query)
                    .accessibilityIdentifier("files.search")
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !query.isEmpty {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly)
                }
            }
            .padding(10)
            .foregroundStyle(.secondary)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            List {
                ForEach(filtered) { entry in
                    Button {
                        if entry.kind == .dir {
                            open(folder + [entry.name])
                        } else {
                            selected = entry
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.symbol)
                                .font(.title2)
                                .foregroundStyle(entry.kind == .dir ? Color.accentColor : Color.secondary)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.name).lineLimit(1).truncationMode(.middle)
                                if let metadata = entry.metadata {
                                    Text(metadata).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                            if entry.kind == .dir {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                    }
                    .disabled(entry.kind == .other)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("files.entry.\(entry.name)")
                    .listRowBackground(entry.id == selected?.id ? Color.accentColor.opacity(0.12) : Color.clear)
                }
                if next != nil {
                    Button("载入更多项目") {
                        loading = true
                        refreshID = UUID()
                    }.disabled(loading)
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if !loading && filtered.isEmpty && next == nil {
                    if directoryFailed {
                        ContentUnavailableView("未能打开目录", systemImage: "folder.badge.questionmark",
                                               description: Text("请刷新目录或返回上一级。"))
                    } else if query.isEmpty {
                        ContentUnavailableView("此目录为空", systemImage: "folder")
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
        }
        .background(Color(uiColor: .systemBackground))
    }

    private func open(_ directory: [String]) {
        folder = directory
        entries = []
        selected = nil
        next = nil
        query = ""
        uploaded = nil
        directoryFailed = false
        loading = true
        refreshID = UUID()
    }

    @MainActor private func loadPage(selectExample: Bool) async {
        guard loading, !Task.isCancelled else { return }
        let request = refreshID
        do {
            let page = try await files.page(in: folder, after: next)
            guard request == refreshID, !Task.isCancelled else { return }
            entries += page.entries
            next = page.next
            if selectExample && api == nil && folder.isEmpty {
                selected = entries.first { $0.kind == .file }
            }
        } catch {
            guard request == refreshID, !Task.isCancelled else { return }
            directoryFailed = entries.isEmpty
            self.error = error.localizedDescription
        }
        loading = false
    }

    private enum Transfer {
        case upload(URL)
        case download(WorkspaceFile)
    }

    @MainActor private func startTransfer(_ action: Transfer) {
        guard transfer == nil else { return }
        uploaded = nil
        fraction = 0
        let progress: WorkspaceFiles.Progress = { done, total in
            fraction = total > 0 ? Double(done) / Double(total) : 1
        }
        transfer = Task {
            defer { transfer = nil }
            do {
                switch action {
                case .upload(let url):
                    transferLabel = "正在上传 \(url.lastPathComponent)"
                    try await files.upload(url, to: folder, progress: progress)
                    try Task.checkCancellation()
                    open(folder)
                    uploaded = url.lastPathComponent
                case .download(let file):
                    transferLabel = "正在下载 \(file.name)"
                    let result = try await files.download(file, in: folder, progress: progress)
                    try Task.checkCancellation()
                    download = result
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private var transferStatus: some View {
        if let transfer {
            HStack(spacing: 16) {
                ProgressView(value: fraction) { Text(transferLabel).lineLimit(1).truncationMode(.middle) }
                Text(fraction, format: .percent).monospacedDigit()
                Button("取消") { transfer.cancel() }
            }
            .padding()
            .background(.regularMaterial)
        } else if let uploaded {
            HStack {
                Label("已上传 \(uploaded)", systemImage: "checkmark.circle.fill").lineLimit(1)
                Spacer()
                Button("关闭", systemImage: "xmark") { self.uploaded = nil }.labelStyle(.iconOnly)
            }
            .padding()
            .background(.regularMaterial)
        }
    }
}

private extension WorkspaceFile {
    var symbol: String {
        if kind == .dir { return "folder.fill" }
        if kind == .other { return "doc.badge.ellipsis" }
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        if type?.conforms(to: .image) == true { return "photo" }
        if type?.conforms(to: .movie) == true { return "film" }
        return "doc.text"
    }

    var metadata: String? {
        var parts = [String]()
        if let bytes { parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        if let modified {
            parts.append(Date(timeIntervalSince1970: modified).formatted(date: .abbreviated, time: .shortened))
        }
        if kind == .other { parts.append("特殊文件") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

private struct FileDetail: View {
    let files: WorkspaceFiles
    let file: WorkspaceFile
    let folder: [String]
    let split: Bool
    let close: () -> Void
    let save: () -> Void
    @State private var preview: FilePreview?
    @State private var error: String?
    @State private var retry = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if !split {
                    Button("返回列表", systemImage: "chevron.left", action: close)
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 36, minHeight: 44)
                }
                Text(file.name).font(.title3.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                if files.api != nil {
                    Button("存储到文件", systemImage: "arrow.down.to.line", action: save)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderedProminent)
                }
            }
            Text([file.metadata, file.permissions].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            Group {
                switch preview {
                case .image(let image):
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFit()
                case .text(let value, let truncated):
                    ScrollView {
                        Text(value.isEmpty ? "（空文件）" : value)
                            .accessibilityIdentifier("files.text")
                            .font(.system(.callout, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding()
                        if truncated { Text("仅显示前 65,536 个字符").font(.caption).foregroundStyle(.secondary) }
                    }
                case .unavailable(let reason):
                    ContentUnavailableView("无法预览", systemImage: "doc", description: Text(reason))
                case nil:
                    if let error {
                        ContentUnavailableView {
                            Label("预览失败", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("重试") { retry = UUID() }
                        }
                    } else {
                        ProgressView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
        }
        .padding()
        .task(id: retry) {
            error = nil
            do {
                let result = try await files.preview(file, in: folder)
                if !Task.isCancelled { preview = result }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct FileSavePicker: UIViewControllerRepresentable {
    let file: WorkspaceDownload
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let dismiss: DismissAction
        init(dismiss: DismissAction) { self.dismiss = dismiss }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { dismiss() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            dismiss()
        }
    }
}
