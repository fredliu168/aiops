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
    @State private var iconView = false
    @FocusState private var searching: Bool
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
            let width = geometry.size.width
            let split = width >= 650 && !textSize.isAccessibilitySize
            VStack(spacing: 0) {
                if split || selected == nil {
                    finderBar(compact: width < 555 || textSize.isAccessibilitySize)
                    MacStyle.separator.frame(height: 1)
                }
                HStack(spacing: 0) {
                    if split || selected == nil {
                        browser.frame(width: split ? min(460, width * 0.45) : nil)
                    }
                    if split { MacStyle.separator.frame(width: 1) }
                    if let selected {
                        FileDetail(files: files, file: selected, folder: folder, split: split) {
                            self.selected = nil
                        } save: {
                            startTransfer(.download(selected))
                        }
                        .id(selected.id)
                    } else if split {
                        ContentUnavailableView("选择文件", systemImage: "doc.text.magnifyingglass",
                                               description: Text("在左侧选择文件，查看内容和权限。"))
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .disabled(transfer != nil)
            .task(id: refreshID) { await loadPage(selectExample: split) }
        }
        .background(MacStyle.canvas)
        .safeAreaInset(edge: .bottom) { transferStatus }
        .onChange(of: query) { _, _ in
            if let selected, !filtered.contains(where: { $0.id == selected.id }) { self.selected = nil }
        }
        .macWindowToolbar {
            if api != nil {
                Button("上传文件", systemImage: "square.and.arrow.up") { importing = true }
                    .disabled(loading || directoryFailed || transfer != nil)
            }
            Button("刷新目录", systemImage: "arrow.clockwise") { open(folder) }
                .disabled(loading || transfer != nil)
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

    private func finderBar(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            HStack(spacing: 6) {
                Button {
                    open(Array(folder.dropLast()))
                } label: {
                    Image(systemName: "chevron.left").fontWeight(.semibold)
                        .frame(width: 40, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("上一级")
                .disabled(folder.isEmpty)
                Image(desktop: "folder").resizable().scaledToFit().frame(width: 23, height: 23)
                breadcrumbs
                Spacer(minLength: 0)
                if !textSize.isAccessibilitySize {
                    Picker("显示方式", selection: $iconView) {
                        Label("图标视图", systemImage: "square.grid.2x2").tag(true)
                        Label("列表视图", systemImage: "list.bullet").tag(false)
                    }
                    .pickerStyle(.segmented).labelStyle(.iconOnly)
                    .frame(width: 94)
                }
            }
            search.frame(maxWidth: compact ? .infinity : 208)
        }
        .font(.subheadline)
        .foregroundStyle(MacStyle.text)
        .padding(.leading, 6).padding(.trailing, 14)
        .padding(.vertical, 4)
        .background(MacStyle.canvas)
    }

    private var breadcrumbs: some View {
        let names = Array((["工作目录"] + folder).enumerated())
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(names, id: \.offset) { index, name in
                    if index == folder.count {
                        Text(name).fontWeight(.semibold)
                    } else {
                        Button(name) { open(Array(folder.prefix(index))) }
                            .foregroundStyle(MacStyle.secondary)
                            .frame(minHeight: 44)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(MacStyle.secondary)
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            Menu {
                ForEach(names, id: \.offset) { index, name in
                    Button(name) { open(Array(folder.prefix(index))) }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(folder.last ?? "工作目录").fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .frame(minHeight: 44)
            }
        }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(MacStyle.secondary)
            TextField(next == nil ? "搜索当前目录" : "搜索已载入的项目", text: $query)
                .accessibilityIdentifier("files.search")
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .textFieldStyle(.plain).focused($searching)
            if !query.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly).foregroundStyle(MacStyle.secondary)
            }
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 32)
        .background(MacStyle.field, in: .rect(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(searching ? Color.accentColor : MacStyle.separator, lineWidth: searching ? 2 : 1)
                .allowsHitTesting(false)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { searching = true }
    }

    private var browser: some View {
        let items = filtered
        let tiles = iconView && !textSize.isAccessibilitySize
        let columns = tiles ? [GridItem(.adaptive(minimum: 98), spacing: 8)] : [GridItem(.flexible())]
        return VStack(spacing: 0) {
            if !tiles && !textSize.isAccessibilitySize {
                HStack {
                    Text("名称")
                    Spacer()
                    Text("大小")
                }
                .font(.caption.weight(.medium)).foregroundStyle(MacStyle.secondary)
                .padding(.horizontal, 18).frame(minHeight: 30)
                MacStyle.separator.frame(height: 1)
            }
            ScrollView {
                LazyVGrid(columns: columns, spacing: tiles ? 12 : 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                        entryButton(entry, tile: tiles, striped: !tiles && index.isMultiple(of: 2))
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, tiles ? 14 : 5)
                if next != nil {
                    Button("载入更多项目") {
                        loading = true
                        refreshID = UUID()
                    }
                    .disabled(loading).frame(minHeight: 44)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if !loading && items.isEmpty && next == nil {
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
            MacStyle.separator.frame(height: 1)
            HStack(spacing: 6) {
                if loading { ProgressView().controlSize(.small) }
                Text("\(items.count)\(next == nil ? "" : "+") 项")
                if selected != nil { Text("· 已选择 1 项") }
            }
            .font(.caption).foregroundStyle(MacStyle.secondary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(MacStyle.canvas)
        }
        .background(MacStyle.surface)
    }

    private func entryButton(_ entry: WorkspaceFile, tile: Bool, striped: Bool) -> some View {
        let picked = entry.id == selected?.id
        let layout = tile ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        return Button {
            searching = false
            if entry.kind == .dir {
                open(folder + [entry.name])
            } else {
                selected = entry
            }
        } label: {
            layout {
                Image(desktop: entry.icon).resizable().scaledToFit()
                    .frame(width: tile ? 56 : 28, height: tile ? 56 : 28)
                VStack(alignment: tile ? .center : .leading, spacing: 2) {
                    Text(entry.name).font(tile ? .footnote : .subheadline)
                        .fontWeight(picked ? .semibold : .regular)
                        .lineLimit(tile ? 2 : 1).truncationMode(.middle)
                    if !tile, let subtitle = entry.subtitle {
                        Text(subtitle).font(.caption).lineLimit(1).foregroundStyle(MacStyle.secondary)
                    }
                }
                if !tile {
                    Spacer(minLength: 2)
                    if entry.kind == .dir {
                        Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(MacStyle.secondary)
                    } else if let size = entry.size {
                        Text(size).font(.caption).lineLimit(1).foregroundStyle(MacStyle.secondary)
                            .layoutPriority(1)
                    }
                }
            }
            .padding(.horizontal, tile ? 4 : 10).padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: tile ? 106 : 46)
            .contentShape(Rectangle())
            .foregroundStyle(MacStyle.text)
            .background(picked ? Color.accentColor.opacity(0.16) : (striped ? MacStyle.canvas : Color.clear),
                        in: .rect(cornerRadius: 6))
        }
        .disabled(entry.kind == .other)
        .buttonStyle(.plain)
        .accessibilityIdentifier("files.entry.\(entry.name)")
        .accessibilityAddTraits(picked ? .isSelected : [])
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
    var icon: String {
        if kind == .dir { return "folder" }
        let ext = (name as NSString).pathExtension.lowercased()
        if ["json", "xml", "plist", "yaml", "yml", "toml", "conf", "ini"].contains(ext) { return "config" }
        let type = UTType(filenameExtension: ext)
        if type?.conforms(to: .image) == true { return "image" }
        if type?.conforms(to: .archive) == true { return "archive" }
        if type?.conforms(to: .sourceCode) == true { return "code" }
        if type?.conforms(to: .text) == true || ["md", "log"].contains(ext) { return "text" }
        return "file"
    }

    var size: String? {
        bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
    }

    var subtitle: String? {
        if kind == .other { return "特殊文件" }
        return modified.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) }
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if !split {
                    Button(action: close) {
                        Image(systemName: "chevron.left").fontWeight(.semibold)
                            .frame(width: 40, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("返回列表")
                }
                Image(desktop: file.icon).resizable().scaledToFit().frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text([file.size, file.subtitle].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(MacStyle.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if files.api != nil {
                    Button(action: save) {
                        Image(systemName: "square.and.arrow.down")
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("存储到文件")
                }
            }
            .padding(.leading, split ? 16 : 4).padding(.trailing, 10)
            .frame(minHeight: 64)
            MacStyle.separator.frame(height: 1)
            Group {
                switch preview {
                case .image(let image):
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFit().padding(10)
                case .text(let value, let truncated):
                    ScrollView {
                        Text(value.isEmpty ? "（空文件）" : value)
                            .accessibilityIdentifier("files.text")
                            .font(.system(.subheadline, design: .monospaced)).lineSpacing(4)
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
            .background(MacStyle.surface)
            MacStyle.separator.frame(height: 1)
            HStack(spacing: 6) {
                Label("只读预览", systemImage: "eye")
                Spacer()
                if let permissions = file.permissions {
                    Text("权限")
                    Text(permissions).monospaced()
                }
            }
            .font(.caption).foregroundStyle(MacStyle.secondary)
            .padding(.leading, 14).padding(.trailing, 26).frame(minHeight: 30)
        }
        .background(MacStyle.canvas)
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
