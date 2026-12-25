part of 'main.dart';

// Query the current process's effective file access, including macOS ACLs.
final _access = ffi.DynamicLibrary.process()
    .lookupFunction<
      ffi.Int32 Function(ffi.Pointer<Utf8>, ffi.Int32),
      int Function(ffi.Pointer<Utf8>, int)
    >('access');

bool _macWritable(File file) =>
    Platform.isMacOS &&
    using(
      (arena) =>
          _access(file.path.toNativeUtf8(allocator: arena), 2) == 0 &&
          _access(file.parent.path.toNativeUtf8(allocator: arena), 2) == 0,
    );

/// 本地文件浏览面板：把本机目录映射到文件管理里，和远程目录互相拷贝。
///
/// 沙盒应用只能访问「用户选择过的目录」和「下载目录」，所以这里默认打开
/// 下载目录，其它位置用「选择目录…」授权后即可浏览。
class LocalBrowserPanel extends StatefulWidget {
  const LocalBrowserPanel({
    super.key,
    required this.initialDirectory,
    required this.remoteCount,
    this.remoteDirectory,
    required this.onDirectoryChanged,
    required this.onUpload,
    required this.onDownloadHere,
  });

  /// 打开时的本地目录。
  final String initialDirectory;

  /// 远程当前选中的条目数，用来决定「粘贴远程文件」是否可用。
  final int remoteCount;
  final String? remoteDirectory;

  /// 目录变化时回传给文件面板，下次打开直接停在这里。
  final ValueChanged<String> onDirectoryChanged;

  /// 把本地选中的条目上传到远程当前目录。
  final Future<void> Function(List<String> paths) onUpload;

  /// 把远程选中的条目下载到这个本地目录。
  final Future<void> Function(String directory) onDownloadHere;

  @override
  State<LocalBrowserPanel> createState() => _LocalBrowserPanelState();
}

class _LocalEntry {
  _LocalEntry(
    this.name,
    this.path, {
    required this.isDirectory,
    required this.isFile,
    this.size = 0,
    this.modified,
    required this.permissions,
  });

  final String name;
  final String path;
  final bool isDirectory, isFile;
  final int size;
  final DateTime? modified;
  final String permissions;
  late final row = <String, dynamic>{
    'name': name,
    'kind': isDirectory
        ? 'dir'
        : isFile
        ? 'file'
        : 'other',
    'bytes': isDirectory ? null : size,
    'modified': modified == null
        ? null
        : modified!.millisecondsSinceEpoch / 1000,
    'permissions': permissions,
    'entry': this,
  };
}

class _LocalBrowserPanelState extends State<LocalBrowserPanel>
    with _FinderPresentation<LocalBrowserPanel> {
  late String path = widget.initialDirectory;
  final thumbnails = _FileThumbnails();
  List<_LocalEntry> entries = [];
  @override
  final selected = <String>{};
  String? error;
  bool loading = false;
  bool uploading = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final dir = Directory(path);
      final rows = <_LocalEntry>[];
      await for (final item in dir.list(followLinks: false)) {
        final name = item.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        final stat = await item.stat();
        rows.add(
          _LocalEntry(
            name,
            item.path,
            isDirectory: stat.type == FileSystemEntityType.directory,
            isFile: item is File && stat.type == FileSystemEntityType.file,
            size: stat.size,
            modified: stat.modified,
            permissions: stat.modeString(),
          ),
        );
      }
      if (!mounted) return;
      setState(() {
        entries = rows;
        selected.retainAll(rows.map((e) => e.path));
        loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        loading = false;
        error = '无法读取 $path：${_friendlyFsError(e)}';
        entries = [];
        selected.clear();
      });
    }
  }

  String _friendlyFsError(Object error) {
    if (error is FileSystemException) {
      return error.osError?.message ?? error.message;
    }
    return error.toString();
  }

  Future<void> enter(String target) async {
    path = target;
    selected.clear();
    widget.onDirectoryChanged(target);
    await load();
  }

  Future<void> goUp() async {
    final parent = Directory(path).parent;
    if (parent.path == path) return;
    await enter(parent.path);
  }

  Future<void> chooseDirectory() async {
    final picked = await FilePicker.pickDirectory(dialogTitle: '选择本地目录');
    if (picked == null) return;
    await enter(localPathFrom(picked));
  }

  Future<void> upload() async {
    if (selected.isEmpty || uploading) return;
    setState(() => uploading = true);
    try {
      await widget.onUpload(selected.toList());
      if (!mounted) return;
      setState(() => uploading = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '已上传 ${selected.length} 项到 ${widget.remoteDirectory ?? '远程当前目录'}',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        uploading = false;
        this.error = '$error';
      });
    }
  }

  Future<void> downloadHere() async {
    try {
      await widget.onDownloadHere(path);
      if (mounted) await load();
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  Future<void> copyToClipboard() async {
    final files = selected.toList();
    if (files.isEmpty) return;
    try {
      await Pasteboard.writeFiles(files);
      if (mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('已复制 ${files.length} 项到剪贴板')));
      }
    } catch (error) {
      if (mounted) setState(() => this.error = '写入剪贴板失败：$error');
    }
  }

  @override
  bool get busy => loading || uploading || opening;
  @override
  bool get canNavigate => !busy;
  @override
  bool get writable => true;
  @override
  void selectAllFiles(bool all) => setState(() {
    selected.clear();
    if (all) {
      selected.addAll(entries.where((e) => !e.isDirectory).map((e) => e.path));
    }
  });

  bool? showTree;
  bool large = false, opening = false;
  bool _canPreviewFile(_LocalEntry entry) =>
      entry.isFile &&
      ((Platform.isMacOS && _embeddedDocument(entry.name)) ||
          !binaryFileExtensions.contains(
            entry.name.toLowerCase().split('.').last,
          ));

  Future<void> _openSelectedText() async {
    final files = entries
        .where((e) => selected.contains(e.path) && _canPreviewFile(e))
        .toList();
    for (final file in files) {
      if (!mounted || busy) break;
      await _previewFile(file);
    }
  }

  // Stage beside the original so a failed write leaves the document intact.
  Future<void> _saveExisting(
    File file,
    Uint8List original,
    Uint8List bytes,
  ) async {
    const limit = _FilesPanelState.textEditLimit;
    if (bytes.length > limit) throw StateError('文件超过 4 MiB');
    Future<void> verify() async {
      if (!_macWritable(file)) throw StateError('文件或目录不可写');
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != original.length ||
          await sha256.bind(file.openRead(0, original.length)).first !=
              sha256.convert(original)) {
        throw StateError('文件已更改，请重新打开');
      }
    }

    await verify();
    final temp = await file.parent.createTemp('.xingxun-save-');
    try {
      final staged = await file.copy('${temp.path}/data');
      await staged.writeAsBytes(bytes, flush: true);
      await verify();
      await staged.rename(file.path);
    } finally {
      await temp.delete(recursive: true);
    }
    if (mounted && file.parent.path == path) await load();
  }

  Future<void> _previewFile(_LocalEntry entry) async {
    if (busy) return;
    setState(() {
      opening = true;
      error = null;
    });
    try {
      final document = Platform.isMacOS && _embeddedDocument(entry.name);
      final limit = document
          ? 128 * 1024 * 1024
          : _FilesPanelState.textEditLimit;
      final limitMessage = document ? '文档预览上限为 128 MiB' : '文本预览上限为 4 MiB';
      if (entry.size > limit) throw StateError(limitMessage);
      final file = await File(entry.path).open();
      final Uint8List bytes;
      try {
        bytes = await file.read(min(await file.length(), limit + 1));
      } finally {
        await file.close();
      }
      if (bytes.length > limit) throw StateError(limitMessage);
      if (!mounted) return;
      final target = File(entry.path);
      var saved = bytes;
      Future<void> save(Uint8List next) async {
        await _saveExisting(target, saved, next);
        saved = next;
      }

      final editable =
          Platform.isMacOS &&
          bytes.length <= _FilesPanelState.textEditLimit &&
          _macWritable(target);
      if (!mounted) return;
      if (editable &&
          _FilesPanelState.excelExtension.contains(
            entry.name.split('.').last.toLowerCase(),
          )) {
        _openFloatingEditor(
          context,
          (_, close) => ExcelEditorWindow(
            name: entry.name,
            path: entry.path,
            bytes: bytes,
            onClose: close,
            onSave: save,
          ),
          title: entry.name,
          iconAsset: 'assets/macos-icons/excel.png',
        );
        return;
      }
      if (document) {
        openDocumentFileWindow(
          context,
          name: entry.name,
          path: entry.path,
          bytes: bytes,
        );
        return;
      }
      final text = _decodeFileText(bytes);
      if (text == null) throw StateError('无法按 UTF-8 文本预览此文件');
      if (!mounted) return;
      _openFloatingEditor(
        context,
        title: entry.name,
        (_, _) => FileCodeEditorWindow(
          name: entry.name,
          path: entry.path,
          initialText: text,
          onSave: editable
              ? (value, _) => save(_encodeEditedText(value, bytes))
              : null,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is StateError ? e.message : _friendlyFsError(e),
        );
      }
    } finally {
      if (mounted) setState(() => opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final floating = context
        .dependOnInheritedWidgetOfExactType<_FloatingEditorScope>();
    void close() {
      if (floating != null) {
        floating.close(false);
      } else {
        Navigator.maybePop(context);
      }
    }

    if (floating != null) floating.dock.requestClose = close;
    return _WindowKeys(
      onClose: close,
      child: Theme(
        data: _macPanelTheme(Theme.of(context)),
        child: _MovableFileFrame(
          large: large,
          onRestore: () => setState(() => large = false),
          maxWidth: 1060,
          maxHeight: 680,
          inset: floating == null ? 24 : 80,
          builder: (move, _) => _MacWindowFrame(
            title: Text(_ui(context, '本地文件')),
            unifiedToolbar: true,
            zoomed: large,
            onMove: move,
            onZoom: () => setState(() => large = !large),
            active: floating?.active ?? true,
            onClose: close,
            onMinimize: floating == null ? close : floating.minimize,
            child: LayoutBuilder(builder: _window),
          ),
        ),
      ),
    );
  }

  Widget _window(BuildContext context, BoxConstraints bounds) {
    final chrome = context
        .dependOnInheritedWidgetOfExactType<_MacWindowToolbar>();
    final width = bounds.maxWidth;
    final tree = width >= 510 && (showTree ?? width >= 620);
    final side = tree ? (width * .225).clamp(166.0, 206.0) : 0.0;
    final controls = Row(
      children: [
        if (width >= 510)
          IconButton(
            tooltip: _ui(context, '侧边栏'),
            onPressed: () => setState(() => showTree = !tree),
            icon: _FinderIcon.sidebar,
          ),
        IconButton(
          tooltip: _ui(context, '上一级'),
          onPressed: busy || path == Directory(path).parent.path ? null : goUp,
          icon: const Icon(Icons.keyboard_arrow_up),
        ),
        Expanded(
          child: Text(
            widget.remoteDirectory == null
                ? _ui(context, '本地文件')
                : '${_ui(context, '本地文件')}  ↔  ${widget.remoteDirectory}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
          ),
        ),
        IconButton(
          tooltip: _ui(context, '刷新'),
          onPressed: busy ? null : load,
          icon: const Icon(Icons.refresh_rounded, size: 19),
        ),
        IconButton(
          tooltip: _ui(context, '选择目录…'),
          onPressed: busy ? null : chooseDirectory,
          icon: const Icon(Icons.folder_open_outlined, size: 19),
        ),
      ],
    );

    return Column(
      children: [
        finderToolbarFrame(side, chrome, controls),
        Expanded(
          child: Row(
            children: [
              if (tree) SizedBox(width: side, child: _sidebar()),
              Expanded(child: _table(width - side)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sidebar() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    String label(String directory) =>
        Directory(directory).uri.pathSegments
            .where((s) => s.isNotEmpty)
            .lastOrNull ??
        directory;
    final initial = widget.initialDirectory;
    return Material(
      color: dark ? const Color(0xff29292c) : const Color(0xffeeeeee),
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 9),
        children: [
          _sidebarRow(
            _ui(context, '选择目录…'),
            Icons.folder_open_outlined,
            chooseDirectory,
            active: false,
          ),
          _sidebarRow(
            label(initial),
            Icons.folder_outlined,
            () => enter(initial),
            active: path == initial,
          ),
          if (path != initial)
            _sidebarRow(
              label(path),
              Icons.folder_open_outlined,
              load,
              active: true,
            ),
        ],
      ),
    );
  }

  Widget _table(double width) => Column(
    children: [
      finderHeader(entries.where((e) => !e.isDirectory).length, width),
      if (error != null)
        Text(
          error!,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      Expanded(child: _localQuickLook(_list(width))),
      const Divider(height: 1),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        child: Row(
          children: [
            entryIcon(path, 'dir', size: 16),
            const SizedBox(width: 5),
            Expanded(
              child: Tooltip(
                message: path,
                child: Text(
                  path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
            if (width >= 420)
              Text(
                '远程选中 ${widget.remoteCount} 项',
                style: const TextStyle(fontSize: 11, color: muted),
              ),
          ],
        ),
      ),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(width: max(530, width), child: _actions()),
      ),
    ],
  );

  Widget _localIcon(_LocalEntry entry) {
    final fallback = entryIcon(
      entry.name,
      entry.isDirectory ? 'dir' : 'file',
      size: 18,
    );
    if (!entry.isFile || !_canPreviewImage(entry.name, entry.size)) {
      return fallback;
    }
    return thumbnails.icon(
      entry: entry,
      identity: entry,
      name: entry.name,
      read: (_) => _readLocalThumbnail(entry),
      size: 18,
      fallback: fallback,
    );
  }

  Widget _list(double width) {
    if (loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (entries.isEmpty) {
      return Center(child: Text(error == null ? _ui(context, '这个目录是空的') : ''));
    }
    final rows = entries.map((entry) => entry.row).toList();
    sortFiles(rows);
    return ListView.builder(
      padding: const EdgeInsets.only(top: 5, bottom: 12),
      itemCount: rows.length,
      itemBuilder: (_, i) {
        final row = rows[i];
        final entry = row['entry'] as _LocalEntry;
        final picked = selected.contains(entry.path);
        void toggle() => setState(() {
          if (!selected.remove(entry.path)) selected.add(entry.path);
        });
        final preview = _canPreviewFile(entry);
        void open() =>
            entry.isDirectory ? enter(entry.path) : _previewFile(entry);
        return finderTile(
          picked: picked,
          active: !busy && !entry.isDirectory,
          stripe: i.isOdd,
          height: 20,
          dir: entry.isDirectory,
          open: !busy && (entry.isDirectory || preview) ? open : null,
          toggle: toggle,
          content: Listener(
            onPointerDown: !busy && preview
                ? (event) {
                    if (event.buttons == 1) toggle();
                  }
                : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onSecondaryTapUp: (event) => showPathMenu(
                event.globalPosition,
                File(entry.path).absolute.path,
                directory: entry.isDirectory,
              ),
              onDoubleTap: !busy && preview ? open : null,
              onTap: busy || preview
                  ? null
                  : entry.isDirectory
                  ? open
                  : toggle,
              child: finderCells(
                row,
                width,
                picked,
                _localIcon(entry),
                (name, style) => Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _actions() => Padding(
    padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
    child: Row(
      children: [
        Text(
          selected.isEmpty
              ? _ui(context, '未选择本地文件')
              : '已选 ${selected.length} 项',
          style: const TextStyle(fontSize: 12, color: muted),
        ),
        if (selected.length == 1 && isGalleryImage(selected.single))
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                _english(context) ? 'Space to preview' : '空格键快速预览',
                style: const TextStyle(fontSize: 11, color: muted),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          )
        else
          const Spacer(),
        TextButton.icon(
          onPressed: selected.isEmpty ? null : copyToClipboard,
          icon: const Icon(Icons.copy_all_outlined, size: 15),
          label: const _UiLabel('复制'),
        ),
        const SizedBox(width: 6),
        FilledButton.icon(
          onPressed: selected.isEmpty || uploading ? null : upload,
          icon: uploading
              ? const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.upload_outlined, size: 15),
          label: const _UiLabel('上传到远程'),
        ),
        const SizedBox(width: 8),
        OutlinedButton.icon(
          onPressed: widget.remoteCount == 0 ? null : downloadHere,
          icon: const Icon(Icons.download_outlined, size: 15),
          label: const _UiLabel('远程文件下载到此'),
        ),
      ],
    ),
  );
}

Uint8List _encodeEditedText(String value, Uint8List original) {
  final bom =
      original.length >= 3 &&
      original[0] == 0xef &&
      original[1] == 0xbb &&
      original[2] == 0xbf;
  final firstBreak = original.indexOf(10);
  if (firstBreak > 0 && original[firstBreak - 1] == 13) {
    value = value.replaceAll(RegExp(r'\r?\n'), '\r\n');
  }
  return utf8.encode(bom ? '\uFEFF$value' : value);
}
