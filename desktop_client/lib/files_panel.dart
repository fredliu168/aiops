part of 'main.dart';

/// 目标目录里已存在同名文件时，改成 `name (1).ext`、`name (2).ext` …
Future<String> availableName(String folder, String name) async {
  var candidate = name;
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var i = 1; i < 1000; i++) {
    final type = await FileSystemEntity.type(
      '$folder/$candidate',
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) return candidate;
    candidate = '$stem ($i)$ext';
  }
  throw StateError('目标目录里同名文件过多：$name');
}

/// 依次尝试 [candidates]，返回第一个能创建并写入文件的目录。
///
/// 沙盒应用里很多路径（例如容器内的 Downloads）看起来存在但写不了，
/// 所以要实打实地建一个临时目录 + 写一个小文件来确认。
Future<String?> firstWritableDirectory(
  Iterable<String> candidates, {
  Future<bool> Function(String path)? probe,
}) async {
  for (final path in candidates) {
    if (path.isEmpty) continue;
    final ok = probe == null ? _canWriteDirectory(path) : await probe(path);
    if (ok) return path;
  }
  return null;
}

/// 用同步 I/O 探测目录可写：只建一个临时目录再删掉，开销很小，
/// 但不受异步调度影响（拖放手势结束时必须立刻拿到结果）。
bool _canWriteDirectory(String path) {
  Directory? probe;
  try {
    final dir = Directory(path);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    probe = dir.createTempSync('.xingxun-probe-');
    return true;
  } on FileSystemException {
    return false;
  } finally {
    try {
      probe?.deleteSync(recursive: true);
    } on FileSystemException {
      // 删不掉也不影响可写判断。
    }
  }
}

/// 一个后台传输任务（上传或下载），不阻塞界面的其它操作。
class FileTransferTask {
  FileTransferTask({required this.label, required this.direction});

  /// 显示名，例如「index.html」。
  final String label;

  /// 上传 / 下载。
  final String direction;

  String detail = '';
  double? fraction;
  bool cancelled = false;
  bool finished = false;
  String? error;
}

/// 传输任务的作用域：让 [status]/[check] 知道当前是在哪个任务里执行，
/// 从而把进度写到任务上而不是全局 busy 状态（下载/上传不再锁界面）。
final _transferZoneKey = Object();

FileTransferTask? get _zoneTask =>
    Zone.current[_transferZoneKey] as FileTransferTask?;

/// 拖出窗口的下载入口，测试里可以替换掉真实传输。
Future<void> Function(List<Map<String, dynamic>> items, String folder)?
dragOutHandler;

/// 读取系统剪贴板里的本地文件路径。
///
/// 单独提出来是为了在测试里替换真实实现：剪贴板插件在单元测试环境里没有平台实现。
Future<List<String>> Function() readClipboardPaths = Pasteboard.files;

/// 过滤出剪贴板里仍然存在的本地路径（空串和不存在的条目会被丢掉）。
Future<List<String>> existingLocalPaths(Iterable<String> candidates) async {
  final paths = <String>[];
  for (final path in candidates) {
    if (path.isEmpty) continue;
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    paths.add(path);
  }
  return paths;
}

class _FileTransfer {
  _FileTransfer(this.api, this.file);
  final ServerApi api;
  final Map<String, Object?> file;
  String? token;
  String? administratorVersion;
  Future<({Uint8List bytes, HttpHeaders headers})> request(
    int offset, {
    Uint8List? body,
    bool probe = false,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      token ??=
          (await api.call({'op': 'transfer', 'file': file}))['token'] as String;
      final req = await api._http.postUrl(api._origin.resolve('/v1/data'));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set('X-Offset', offset.toString());
      if (probe) req.headers.set('X-Probe', '1');
      req.headers.contentType = ContentType.binary;
      req.contentLength = body?.length ?? 0;
      if (body != null) req.add(body);
      final res = await req.close();
      if (res.statusCode == 401 && attempt == 0) {
        await res.drain<void>();
        token = null;
        continue;
      }
      final buffer = BytesBuilder(copy: false);
      await for (final bytes in res) {
        buffer.add(bytes);
        if (buffer.length > 4 * 1024 * 1024) {
          throw const FormatException('文件分块超限');
        }
      }
      final bytes = buffer.takeBytes();
      if (res.statusCode != 200) {
        throw HttpException(
          '文件传输 HTTP ${res.statusCode}：${utf8.decode(bytes.take(512).toList(), allowMalformed: true)}',
        );
      }
      return (bytes: bytes, headers: res.headers);
    }
    throw StateError('文件传输授权失败');
  }

  Future<int> upload(int offset, {Uint8List? body}) async {
    final reply = await request(offset, body: body, probe: body == null);
    return jsonDecode(utf8.decode(reply.bytes))['offset'] as int;
  }

  Future<({Uint8List bytes, int total, String version})> download(
    int offset, {
    bool probe = false,
  }) async {
    if (api.adminUsername != null) {
      final result = await api.call({
        'op': 'range',
        'path': file['path'],
        'offset': offset,
        'probe': probe,
        'version': administratorVersion,
      });
      administratorVersion = result['version'] as String;
      return (
        bytes: base64Decode(result['data'] as String),
        total: (result['total'] as num).toInt(),
        version: administratorVersion!,
      );
    }
    final reply = await request(offset, probe: probe);
    final total = int.tryParse(reply.headers.value('x-total') ?? '');
    final version = reply.headers.value('x-version');
    if (total == null || total < offset || version == null) {
      throw const FormatException('下载响应缺少有效的长度或版本');
    }
    return (bytes: reply.bytes, total: total, version: version);
  }
}

/// 文件管理内部拖动时的载荷：源目录、名称、类型与自身路径。
class _DraggedEntry {
  const _DraggedEntry({
    required this.directory,
    required this.name,
    required this.kind,
    required this.path,
  });
  final String directory;
  final String name;
  final String kind;
  final String path;
}

class _FilesPanel extends StatefulWidget {
  const _FilesPanel({
    super.key,
    required this.api,
    required this.notify,
    this.insertPath,
  });
  final ValueChanged<String>? insertPath;
  final ServerApi api;
  final ValueChanged<String> notify;
  @override
  State<_FilesPanel> createState() => _FilesPanelState();
}

class _FilesPanelState extends State<_FilesPanel> {
  static const chunk = 4 * 1024 * 1024;

  /// 客户端在线编辑的文本上限，与服务端写入上限保持一致。
  static const textEditLimit = 4 * 1024 * 1024;
  String path = '', home = '主目录', activity = '';
  String? workspace;
  bool hidden = false, busy = false, cancelled = false;
  double? progress;

  /// 正在跑和刚跑完的后台传输任务。
  final List<FileTransferTask> transfers = [];

  /// 当前 zone 里正在执行的传输任务（没有就是普通操作）。
  FileTransferTask? get task => _zoneTask;
  final tree = <String, List<Map<String, dynamic>>>{};
  final expanded = <String>{''};
  final selected = <String>{};
  String? selectionAnchor;
  bool iconView = true;
  List<Map<String, dynamic>> get rows => tree[path] ?? [];
  String join(String parent, String child) =>
      parent.isEmpty ? child : '$parent/$child';
  String basename(String p) => p.split(Platform.pathSeparator).last;
  String? get relative => relativeToWorkspace(path);
  String? relativeToWorkspace(String path) {
    final root = workspace;
    if (root == null) return null;
    if (root.isEmpty) return path;
    if (path == root) return '';
    return path.startsWith('$root/') ? path.substring(root.length + 1) : null;
  }

  /// 所有还活着的文件管理面板，用于跨窗口同步目录内容。
  static final _livePanels = <_FilesPanelState>{};

  @override
  void initState() {
    super.initState();
    _livePanels.add(this);
    loadDragOutDir();
    loadLocalDir();
    FocusManager.instance.addEarlyKeyEventHandler(pathCompletionKey);
    run(() async {
      await navigate('');
      if (widget.insertPath != null &&
          workspace != null &&
          workspace!.isNotEmpty) {
        await navigate(workspace!);
      }
    });
  }

  String? pendingDirectory;

  /// 当前目录是否可写：位于工作目录内时可编辑、拖放与右键操作。
  bool get writable => relative != null;
  final _pasteFocus = FocusNode(debugLabel: 'files-paste');

  /// 0 名称、1 大小、2 权限、3 修改时间；默认按名称升序（与服务端返回顺序一致）。
  int sortColumn = 0;
  bool sortAscending = true;

  void openDirectory(String directory) {
    if (busy) {
      pendingDirectory = directory;
      return;
    }
    run(() => navigate(directory));
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      cancelled = false;
      activity = '正在处理';
    });
    try {
      await action();
    } catch (e) {
      if (mounted) widget.notify(e.toString().replaceFirst('Bad state: ', ''));
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          activity = '';
          progress = null;
        });
        final next = pendingDirectory;
        pendingDirectory = null;
        if (next != null) openDirectory(next);
        if (_pendingDirectories.isNotEmpty) {
          final pending = Set<String>.from(_pendingDirectories);
          _pendingDirectories.clear();
          await refreshChangedDirectories(pending);
        }
      }
    }
  }

  void check() {
    if (!mounted) throw StateError('操作已取消');
    final current = task;
    if (current != null) {
      if (current.cancelled) throw StateError('已取消');
      return;
    }
    if (cancelled) throw StateError('操作已取消');
  }

  void status(String label, [double? value]) {
    check();
    final current = task;
    if (current != null) {
      // 后台任务：进度写到任务上，界面其它部分照常可用。
      setState(() {
        current.detail = label;
        current.fraction = value;
      });
      return;
    }
    setState(() {
      activity = label;
      progress = value;
    });
  }

  /// 以前台 busy 状态执行的操作（删除、重命名、解压等结构性操作）。
  /// 传输类操作请用 [startTransfer]，它不会锁住界面。
  Future<void> startTransfer(
    String direction,
    String label,
    Future<void> Function() work,
  ) async {
    final created = FileTransferTask(label: label, direction: direction);
    setState(() => transfers.add(created));
    try {
      await runZoned(work, zoneValues: {_transferZoneKey: created});
      created.finished = true;
      created.fraction = 1;
    } catch (error, stack) {
      created.finished = true;
      debugPrint('文件传输失败：$error\n$stack');
      final message = error.toString().replaceFirst('Bad state: ', '');
      created.error = message;
      if (mounted) widget.notify(message);
    } finally {
      if (mounted) {
        setState(() {});
        // 传输完刷新当前目录（新文件可能出现在列表里）。
        unawaited(refreshChangedDirectories({path}));
        if (created.error == null) {
          // 成功的任务过几秒自己消失，失败/取消的留着让人看见。
          Future<void>.delayed(const Duration(seconds: 4), () {
            if (mounted && created.finished && created.error == null) {
              setState(() => transfers.remove(created));
            }
          });
        }
      }
    }
  }

  Future<List<Map<String, dynamic>>> entries(
    String dir, {
    bool browse = false,
  }) async {
    final result = <Map<String, dynamic>>[];
    String? next;
    do {
      check();
      final page = await widget.api.call({
        'op': browse ? 'home' : 'page',
        'path': dir.isEmpty ? '.' : dir,
        'after': next,
        'hide_hidden': browse && !hidden,
      });
      if (browse) {
        workspace = page['workspace'];
        home = page['home_label'] ?? '主目录';
      }
      result.addAll((page['entries'] as List).cast<Map<String, dynamic>>());
      next = page['next'];
    } while (next != null);
    return result;
  }

  Future<void> navigate(String dir) async {
    final list = await entries(dir, browse: true);
    final ancestors = <String, List<Map<String, dynamic>>>{};
    var parent = '';
    for (final segment in dir.split('/').where((s) => s.isNotEmpty)) {
      if (widget.insertPath == null && !tree.containsKey(parent)) {
        ancestors[parent] = await entries(parent, browse: true);
      }
      parent = join(parent, segment);
    }
    check();
    setState(() {
      tree.addAll(ancestors);
      path = dir;
      location.text = '/$dir';
      tree[dir] = list;
      selected.clear();
      selectionAnchor = null;
      var p = '';
      for (final name in dir.split('/')) {
        expanded.add(p);
        p = join(p, name);
      }
      expanded.add(dir);
    });
  }

  Future<String?> input(
    String title, {
    String initial = '',
    bool multiline = false,
  }) async {
    var value = initial;
    return showMacDialog<String>(
      context: context,
      builder: (ctx) => MacDialog(
        title: Text(title),
        content: SizedBox(
          width: multiline ? 720 : 360,
          child: TextFormField(
            initialValue: initial,
            autofocus: true,
            maxLines: multiline ? 18 : 1,
            onChanged: (v) => value = v,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, value),
            child: const _UiLabel('确定'),
          ),
        ],
      ),
    );
  }

  void valid(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[/\\\x00]')) ||
        (Platform.isWindows && name.contains(':'))) {
      throw StateError('文件名称无效');
    }
  }

  Future<void> blankMenu(Offset position) async {
    if (!mounted || busy || !writable || widget.insertPath != null) return;
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      hit,
      position,
      View.of(context).viewId,
    );
    if (hit.path.any(
      (e) =>
          e.target is RenderMetaData &&
          (e.target as RenderMetaData).metaData == 'file-entry',
    )) {
      return;
    }
    var canPaste = false;
    try {
      canPaste = (await existingLocalPaths(await readClipboardPaths()))
          .isNotEmpty;
    } catch (_) {
      canPaste = false;
    }
    if (!mounted || busy) return;
    final action = await showMacMenu<String>(
      context: context,
      position: position,
      entries: [
        const MacMenuEntry<String>.item(
          '新增文件',
          value: 'file',
          icon: Icons.note_add_outlined,
        ),
        const MacMenuEntry<String>.item(
          '新建文件夹',
          value: 'folder',
          icon: Icons.create_new_folder_outlined,
        ),
        if (canPaste)
          const MacMenuEntry<String>.item(
            '粘贴',
            value: 'paste',
            icon: Icons.content_paste,
          ),
        const MacMenuEntry<String>.divider(),
        const MacMenuEntry<String>.item(
          '拖放下载目录…',
          value: 'dragOut',
          icon: Icons.download_for_offline_outlined,
        ),
      ],
    );
    if (action == null || !mounted) return;
    if (action == 'paste') {
      await pasteFromClipboard();
    } else if (action == 'dragOut') {
      await chooseDragOutDir();
    } else {
      await run(() => create(action == 'folder'));
    }
  }

  bool blankSelectionTap = false;
  Widget blankSurface(Widget child) => GestureDetector(
    key: const ValueKey('file-blank-surface'),
    behavior: HitTestBehavior.opaque,
    onTapDown: (event) {
      final hit = HitTestResult();
      WidgetsBinding.instance.hitTestInView(
        hit,
        event.globalPosition,
        View.of(context).viewId,
      );
      blankSelectionTap = !hit.path.any(
        (e) =>
            e.target is RenderMetaData &&
            (e.target as RenderMetaData).metaData == 'file-entry',
      );
    },
    onTapCancel: () => blankSelectionTap = false,
    onTapUp: (_) {
      if (!blankSelectionTap) return;
      blankSelectionTap = false;
      Future.microtask(() {
        if (mounted && !busy) {
          setState(() {
            selected.clear();
            selectionAnchor = null;
          });
        }
      });
    },
    onSecondaryTapUp: (event) => blankMenu(event.globalPosition),
    child: child,
  );

  Future<void> create(bool folder) async {
    final name = await input(folder ? '新建目录' : '新建文本 · 文件名');
    if (name == null) return;
    valid(name);
    final target = join(relative!, name);
    if (folder) {
      await widget.api.call({'op': 'mkdir', 'path': target});
    } else {
      final content = await input(name, multiline: true);
      if (content == null) return;
      await widget.api.call({
        'op': 'upload',
        'path': target,
        'data': base64Encode(utf8.encode(content)),
      });
    }
    await navigate(path);
    await announceDirectoriesChanged({path}, except: this);
  }

  Future<void> edit(String name, bool append) async {
    final target = join(relative!, name);
    final data = base64Decode(
      (await widget.api.call({'op': 'read', 'path': target}))['data'],
    );
    check();
    // 追加模式从空内容开始；编辑模式必须先确认是可解码的文本。
    final text = append ? '' : decodeText(data);
    if (text == null) {
      widget.notify('$name 不是可编辑的文本文件');
      return;
    }
    await showEditor(
      name: name,
      target: target,
      original: data,
      initialText: text,
      append: append,
    );
  }

  /// 文件后缀（不含点），没有后缀时返回空串。
  String extensionOf(String name) {
    final base = name.toLowerCase().split('/').last;
    final dot = base.lastIndexOf('.');
    return dot > 0 ? base.substring(dot + 1) : '';
  }

  /// 后缀属于已知二进制类型时不做文本编辑。
  bool binaryName(String name) =>
      binaryFileExtensions.contains(extensionOf(name));

  /// 可解码为 UTF-8 且不含 NUL 字节时返回文本，否则按二进制处理。
  String? decodeText(Uint8List data) {
    if (data.take(8192).contains(0)) return null;
    try {
      final text = utf8.decode(data);
      return text.startsWith('\uFEFF') ? text.substring(1) : text;
    } on FormatException {
      return null;
    }
  }

  /// 读取整个文件；超过上限时返回 null。
  Future<Uint8List?> readWhole(String target, int limit) async {
    final transfer = _FileTransfer(widget.api, {
      'direction': 'download',
      'path': target,
    });
    final probe = await transfer.download(0, probe: true);
    check();
    if (probe.total > limit) return null;
    final bytes = BytesBuilder(copy: false);
    await readChunks(target, bytes.add, limit: limit);
    check();
    return bytes.takeBytes();
  }

  /// 读取小文本文件；超过编辑器上限时返回 null，交回原有预览流程。
  Future<Uint8List?> readText(String target) =>
      readWhole(target, textEditLimit);

  /// 在模态文件窗口里查看内容，同时收起列表上的忙碌进度。
  Future<void> showFileWindow(
    String label,
    Widget Function(BuildContext) build,
  ) async {
    if (!mounted) return;
    setState(() {
      busy = false;
      activity = label;
    });
    await showMacDialog<void>(
      context: context,
      barrierDismissible: false,
      barrierColor: const Color(0x47172039),
      builder: build,
    );
  }

  /// 打开代码编辑窗口；保存时带上原始摘要，服务端会拒绝覆盖已变更的文件。
  Future<void> showEditor({
    required String name,
    required String target,
    required Uint8List original,
    required String initialText,
    bool append = false,
  }) async {
    List<int> savedBytes = original;
    _openFloatingEditor(
      context,
      (_, _) => FileCodeEditorWindow(
        name: name,
        path: join(home, target),
        initialText: initialText,
        append: append,
        onSave: (text, appended) async {
          await widget.api.call({
            'op': 'edit',
            'path': target,
            'original': sha256.convert(savedBytes).toString(),
            'text': text,
            'append': appended,
          });
          final bytes = utf8.encode(text);
          savedBytes = appended ? [...savedBytes, ...bytes] : bytes;
          if (mounted) widget.notify('已保存 $name');
        },
      ),
      title: name,
    );
    if (mounted) {
      setState(() {
        busy = false;
        activity = '';
      });
    }
  }

  Future<void> rename(String name) async {
    final next = await input('重命名', initial: name);
    if (next == null || next == name) return;
    valid(next);
    await widget.api.call({
      'op': 'rename',
      'path': join(relative!, name),
      'name': next,
    });
    await navigate(path);
    await announceDirectoriesChanged({path}, except: this);
  }

  Future<void> remove(
    List<Map<String, dynamic>> items, {
    String? parent,
  }) async {
    final directory = parent ?? path;
    final base = relativeToWorkspace(directory);
    if (base == null) throw StateError('所选目录不在可写工作区内');
    final ok = await showMacDialog<bool>(
      context: context,
      builder: (ctx) => MacDialog(
        title: const _UiLabel('删除所选项目？'),
        content: Text(
          '${items.map((e) => e['name']).join('、')}\n目录及其所有内容也将删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const _UiLabel('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    for (final item in items) {
      check();
      final name = item['name'] as String;
      await widget.api.call({
        'op': 'delete',
        'path': join(base, name),
        'recursive': item['kind'] == 'dir',
      });
      if (!mounted) return;
      final deleted = join(directory, name);
      bool inDeletedTree(String p) => p == deleted || p.startsWith('$deleted/');
      setState(() {
        tree[directory]?.removeWhere((row) => row['name'] == name);
        tree.removeWhere((p, _) => inDeletedTree(p));
        expanded.removeWhere(inDeletedTree);
        if (inDeletedTree(path)) {
          path = directory;
          location.text = '/$directory';
          selected.clear();
        } else if (directory == path) {
          selected.remove(name);
        }
      });
    }
    await announceDirectoriesChanged({directory}, except: this);
  }

  Future<void> records() async {
    final rows = (await widget.api.call({
      'op': 'list',
    }, prefix: '/history') as List).cast<Map<String, dynamic>>();
    check();
    if (!mounted) return;
    final retry = await showMacDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => MacDialog(
        title: const _UiLabel('传输记录'),
        content: SizedBox(
          width: 620,
          height: 420,
          child: rows.isEmpty
              ? const Center(child: _UiLabel('暂无传输记录'))
              : ListView(
                  children: [
                    for (final row in rows)
                      ListTile(
                        title: Text("${row['direction']} · ${row['name']}"),
                        subtitle: Text(
                          "${row['path']}\n${_formatSize(row['offset'])} / ${_formatSize(row['total'])} · ${row['state']}",
                        ),
                        trailing:
                            row['direction'] == '上传' && row['state'] != '已完成'
                            ? TextButton(
                                onPressed: () => Navigator.pop(ctx, row),
                                child: const _UiLabel('选择文件续传'),
                              )
                            : null,
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('关闭'),
          ),
        ],
      ),
    );
    if (retry == null) return;
    final file = await FilePicker.pickFile();
    if (file?.path == null) return;
    if (file!.name != retry['name']) throw StateError('请选择原文件');
    final parts = (retry['path'] as String).split('/');
    for (final part in parts) {
      valid(part);
    }
    parts.removeLast();
    await upload(file.path!, parts.join('/'), previous: retry);
    await navigate(path);
  }

  Map<String, dynamic> record(String direction, String target, int total) => {
    'rid': List.generate(
      16,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join(),
    'direction': direction,
    'path': target,
    'name': target.split('/').last,
    'total': total,
    'offset': 0,
    'state': '传输中',
    'id': '',
  };
  Future<void> journal(
    Map<String, dynamic> row,
    int offset,
    String state,
  ) async {
    row['offset'] = offset;
    row['state'] = state;
    await widget.api.call({'op': 'save', 'record': row}, prefix: '/history');
  }

  Future<void> upload(
    String local,
    String base, {
    Map<String, dynamic>? previous,
  }) async {
    check();
    final name = basename(local);
    valid(name);
    final target = join(base, name);
    final type = await FileSystemEntity.type(local, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      await widget.api.call({'op': 'mkdir', 'path': target});
      await for (final child in Directory(local).list(followLinks: false)) {
        await upload(child.path, target);
      }
      return;
    }
    if (type != FileSystemEntityType.file) throw StateError('不支持上传 $name');
    if (widget.api.adminUsername != null) {
      final source = File(local);
      final total = await source.length();
      if (total > 1024 * 1024 * 1024 * 1024) throw StateError('文件超过 1 TiB');
      status('校验 $name');
      final digest = await sha256.bind(source.openRead()).first;
      check();
      final approve = widget.api.privilegedSave;
      if (approve == null) throw StateError('请重新登录管理员');
      final result = await approve({
        'action': 'file_save',
        'path': '/${target.replaceAll(RegExp(r"^/+"), "")}',
        'upload': true,
        'total': total,
        'sha256': digest.toString(),
      });
      final token = result['result']['upload'] as String;
      final handle = await source.open();
      var offset = 0;
      final timer = Stopwatch()..start();
      try {
        do {
          check();
          final bytes = await handle.read(min(512 * 1024, total - offset));
          if (bytes.isEmpty && offset < total) throw StateError('源文件已更改');
          final reply = await widget.api.call({
            'op': 'hostread',
            'operation': {
              'action': 'session_read',
              'session': widget.api.adminSession,
              'token': widget.api.adminReadToken,
              'operation': {
                'action': 'upload_chunk',
                'upload': token,
                'offset': offset,
                'data': base64Encode(bytes),
              },
            },
          });
          if (reply['offset'] != offset + bytes.length)
            throw StateError('上传偏移不匹配');
          offset += bytes.length;
          transferStatus('上传 $name', offset, total, 0, timer);
        } while (offset < total);
      } finally {
        await handle.close();
      }
      return;
    }
    final handle = await File(local).open();
    try {
      final total = await handle.length();
      if (total > 1024 * 1024 * 1024 * 1024) throw StateError('文件超过 1 TiB');
      final hashes = StringBuffer();
      status('校验 $name');
      for (var n = 0; n < total; n += chunk) {
        check();
        hashes.write(sha256.convert(await handle.read(min(chunk, total - n))));
      }
      final op = {
        'direction': 'upload',
        'path': target,
        'total': total,
        'id': sha256.convert(utf8.encode(hashes.toString())).toString(),
      };
      if (previous != null && previous['id'] != op['id']) {
        throw StateError('文件内容与原任务不同');
      }
      final task = previous ?? record('上传', target, total);
      task['id'] = op['id'];
      final transfer = _FileTransfer(widget.api, op);
      var offset = await transfer.upload(0);
      if (offset < 0 || offset > total) throw StateError('服务器返回无效续传位置');
      await handle.setPosition(offset);
      final start = offset;
      final timer = Stopwatch()..start();
      final journalInterval = Stopwatch()..start();
      transferStatus('上传 $name', offset, total, start, timer);
      await journal(task, offset, '传输中');
      try {
        do {
          check();
          final bytes = await handle.read(min(chunk, total - offset));
          if (bytes.isEmpty && offset < total) throw StateError('源文件已更改');
          final next = await transfer.upload(offset, body: bytes);
          if (next != offset + bytes.length) {
            throw StateError('上传偏移不匹配');
          }
          offset += bytes.length;
          transferStatus('上传 $name', offset, total, start, timer);
          if (offset == total || journalInterval.elapsed.inSeconds >= 3) {
            await journal(task, offset, offset == total ? '已完成' : '传输中');
            journalInterval.reset();
          }
        } while (offset < total);
      } catch (_) {
        if (mounted && offset < total) await journal(task, offset, '待续传');
        rethrow;
      }
    } finally {
      await handle.close();
    }
  }

  String? hoveredDirectory;

  /// 内部拖动移动时高亮的目标目录。
  String? dragOverDirectory;

  /// 内部拖动悬停在列表空白处（= 要把条目移动到当前目录）。
  bool dragOverBlank = false;

  /// 最近一次拖动的指针位置（全局坐标），用来判断是否拖出了窗口。
  Offset? dragGlobal;

  /// 每个可见行的 key，框选时用来取矩形做相交判断。
  final _rowKeys = <String, GlobalKey>{};
  GlobalKey _rowKey(String name) =>
      _rowKeys.putIfAbsent(name, () => GlobalKey(debugLabel: 'row-$name'));

  /// 框选状态：按下的位置（全局 + 局部）和初始选中集。
  Offset? marqueeFrom, marqueeTo;
  Offset? marqueeLocalFrom, marqueeLocalTo;
  Set<String> marqueeBase = {};
  bool marqueeActive = false;

  /// 本次按下时该行是否已经是唯一选中项。
  ///
  /// 单击要能选中，再单击才改名；只有「按下之前就已经选中」才算第二击，
  /// 否则会在同一次点击里先选中又立刻改名。
  bool pressedWasSelected = false;

  /// 正在重命名的条目名；为空表示没有内联编辑。
  String? renaming;
  final renameController = TextEditingController();
  final renameFocus = FocusNode(debugLabel: 'file-rename');

  /// 打开一个条目：目录进入、表格进表格编辑器、压缩包解压、其它走预览。
  Future<void> openEntry(Map<String, dynamic> row, String name) async {
    if (row['kind'] == 'dir') {
      await navigate(join(path, name));
      return;
    }
    if (excelExtension.contains(extensionOf(name))) {
      await openSpreadsheet(name);
      return;
    }
    if (isArchiveName(name)) {
      await extract(name);
      return;
    }
    await preview(name);
  }

  /// 把列表/图标区包一层：监听按下拖动做框选，并把选框画在上面。
  Widget marqueeArea(Widget child) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: startMarquee,
    onPointerMove: updateMarquee,
    onPointerUp: (_) => endMarquee(),
    onPointerCancel: (_) => endMarquee(),
    child: Stack(
      children: [
        Positioned.fill(child: child),
        ?marqueeRect(),
      ],
    ),
  );

  /// 在空白处按下拖动：矩形框选。
  ///
  /// 从行上按下仍然是拖动文件（拖放/拖出下载），和 Finder 一致。
  void startMarquee(PointerDownEvent event) {
    if (busy || !writable || event.buttons != 1) return;
    final hit = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      hit,
      event.position,
      View.of(context).viewId,
    );
    // 落在行上就不框选，交给行自己的拖动/点击逻辑。
    final onRow = hit.path.any(
      (entry) =>
          entry.target is RenderMetaData &&
          (entry.target as RenderMetaData).metaData == 'file-entry',
    );
    if (onRow) return;
    final keyboard = HardwareKeyboard.instance;
    final extend = keyboard.isMetaPressed || keyboard.isShiftPressed;
    setState(() {
      marqueeActive = true;
      marqueeFrom = event.position;
      marqueeTo = event.position;
      marqueeLocalFrom = event.localPosition;
      marqueeLocalTo = event.localPosition;
      marqueeBase = extend ? Set<String>.from(selected) : <String>{};
      if (!extend) selected.clear();
    });
  }

  void updateMarquee(PointerMoveEvent event) {
    if (!marqueeActive) return;
    final from = marqueeFrom;
    if (from == null) return;
    final rect = Rect.fromPoints(from, event.position);
    final picked = <String>{...marqueeBase};
    for (final entry in _rowKeys.entries) {
      final box = entry.value.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final origin = box.localToGlobal(Offset.zero);
      if (rect.overlaps(origin & box.size)) picked.add(entry.key);
    }
    setState(() {
      marqueeTo = event.position;
      marqueeLocalTo = event.localPosition;
      selected
        ..clear()
        ..addAll(picked);
      selectionAnchor = picked.isEmpty ? null : picked.last;
    });
  }

  void endMarquee() {
    if (!marqueeActive) return;
    setState(() {
      marqueeActive = false;
      marqueeFrom = null;
      marqueeTo = null;
      marqueeLocalFrom = null;
      marqueeLocalTo = null;
      marqueeBase = {};
    });
  }

  /// 框选时画出来的半透明矩形。
  Widget? marqueeRect() {
    final from = marqueeLocalFrom, to = marqueeLocalTo;
    if (!marqueeActive || from == null || to == null) return null;
    final rect = Rect.fromPoints(from, to);
    if (rect.width < 2 && rect.height < 2) return null;
    return Positioned.fromRect(
      rect: rect,
      child: IgnorePointer(
        child: Container(
          decoration: BoxDecoration(
            color: brandBlue.withValues(alpha: .12),
            border: Border.all(color: brandBlue.withValues(alpha: .7)),
            borderRadius: BorderRadius.circular(3),
          ),
        ),
      ),
    );
  }

  /// 双击进入内联重命名：选中该行，并在行内把文件名变成输入框。
  void startRename(String name) {
    if (!writable || busy) return;
    setState(() {
      selected
        ..clear()
        ..add(name);
      selectionAnchor = name;
      renaming = name;
      renameController.text = name;
      // 默认只选中主文件名，扩展名保持不动，减少误改后缀。
      final dot = name.lastIndexOf('.');
      final end = dot > 0 ? dot : name.length;
      renameController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: end,
      );
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && renaming == name) renameFocus.requestFocus();
    });
  }

  void cancelRename() {
    if (!mounted || renaming == null) return;
    setState(() => renaming = null);
    if (_pasteFocus.canRequestFocus) _pasteFocus.requestFocus();
  }

  /// 提交内联重命名；名字没变或为空就当作取消。
  Future<void> commitRename(String name) async {
    if (!mounted) return;
    final next = renameController.text.trim();
    setState(() => renaming = null);
    if (next.isEmpty || next == name) {
      cancelRename();
      return;
    }
    try {
      valid(next);
      await widget.api.call({
        'op': 'rename',
        'path': join(relative!, name),
        'name': next,
      });
      widget.notify('已重命名为 $next');
      await navigate(path);
      await announceDirectoriesChanged({path}, except: this);
    } catch (error) {
      widget.notify(
        '重命名失败：${error.toString().replaceFirst('Bad state: ', '')}',
      );
    }
  }

  /// 行内显示文件名：重命名时换成输入框。
  Widget fileName(String name, {TextStyle? style}) {
    if (renaming != name) {
      return Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style ?? const TextStyle(color: brandBlue, fontSize: 13),
      );
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): cancelRename,
      },
      child: SizedBox(
        height: 26,
        child: TextField(
          key: const ValueKey('file-rename-input'),
          controller: renameController,
          focusNode: renameFocus,
          autofocus: true,
          style: const TextStyle(fontSize: 13),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => commitRename(name),
          onTapOutside: (_) => cancelRename(),
        ),
      ),
    );
  }

  /// 整个列表区域都接受内部拖放：放在空白处即移动到当前目录。
  ///
  /// 目录行自己的 DragTarget 在命中路径里更深，Flutter 会先让行接受，
  /// 所以行内拖放仍然进入子目录，只有空白处才落到当前目录。
  Widget blankDropTarget(Widget child) {
    if (!writable || busy || widget.insertPath != null) return child;
    return DragTarget<_DraggedEntry>(
      onWillAcceptWithDetails: (details) => canMoveInto(details.data, path),
      onMove: (_) {
        if (mounted && !dragOverBlank) setState(() => dragOverBlank = true);
      },
      onLeave: (_) {
        if (mounted && dragOverBlank) setState(() => dragOverBlank = false);
      },
      onAcceptWithDetails: (details) {
        final dragged = details.data;
        setState(() => dragOverBlank = false);
        run(() => move(dragged, path));
      },
      builder: (context, candidate, rejected) => Stack(
        fit: StackFit.expand,
        children: [
          child,
          if (dragOverBlank)
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: paleBlue.withValues(alpha: .35),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: brandBlue.withValues(alpha: .5)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget dropRow(
    String directory,
    Widget child, {
    bool folder = true,
    Map<String, dynamic>? entry,
    String? sourceDir,
  }) {
    Widget row = MetaData(
      metaData: (owner: this, directory: directory),
      behavior: HitTestBehavior.opaque,
      child: ColoredBox(
        color:
            folder &&
                (hoveredDirectory == directory ||
                    dragOverDirectory == directory)
            ? paleBlue
            : Colors.transparent,
        // 高亮色画在 Material 之上会盖住 ListTile 的水波纹，并触发框架断言；
        // 这里补一层透明 Material，让 ink 绘制在底色之上。
        child: MetaData(
          metaData: 'file-entry',
          child: Material(type: MaterialType.transparency, child: child),
        ),
      ),
    );
    if (entry != null && sourceDir != null) {
      final name = entry['name'] as String;
      final kind = entry['kind'] as String? ?? 'file';
      final file = kind == 'file', dir = kind == 'dir';
      row = movable(
        sourceDir,
        name,
        kind,
        rowGesture(
          entry,
          name,
          file: file,
          dir: dir,
          parent: sourceDir,
          editable: file && writable && (entry['bytes'] ?? 0) <= chunk,
          child: row,
        ),
      );
    }
    // 目录行既是系统拖拽上传的目标，也是内部拖动移动的目标。
    if (!folder || widget.insertPath != null) return row;
    return DragTarget<_DraggedEntry>(
      onWillAcceptWithDetails: (details) =>
          !busy && writable && canMoveInto(details.data, directory),
      onMove: (_) {
        if (mounted && dragOverDirectory != directory) {
          setState(() => dragOverDirectory = directory);
        }
      },
      onLeave: (_) {
        if (mounted && dragOverDirectory == directory) {
          setState(() => dragOverDirectory = null);
        }
      },
      onAcceptWithDetails: (details) {
        final dragged = details.data;
        setState(() => dragOverDirectory = null);
        run(() => move(dragged, directory));
      },
      builder: (context, candidate, rejected) => row,
    );
  }

  /// 给行加上鼠标右键菜单。
  Widget rowGesture(
    Map<String, dynamic> row,
    String name, {
    required String parent,
    required bool file,
    required bool dir,
    required bool editable,
    required Widget child,
  }) => GestureDetector(
    onSecondaryTapDown: (d) => showRowMenu(
      d.globalPosition,
      row,
      name,
      parent: parent,
      file: file,
      dir: dir,
      editable: editable,
    ),
    child: child,
  );

  /// 能否把 [entry] 移进 [directory]：不能是同目录、自身或自身子目录。
  /// 注意这里不判断 busy：move() 由 run() 调用时 busy 已经置位。
  bool canMoveInto(_DraggedEntry entry, String directory) {
    if (entry.directory == directory) return false;
    if (entry.kind != 'dir') return true;
    return directory != entry.path && !directory.startsWith('${entry.path}/');
  }

  /// 把条目移动到目标目录（服务端 `op: move`，保持文件名不变）。
  Future<void> move(_DraggedEntry entry, String directory) async {
    if (!canMoveInto(entry, directory)) return;
    await widget.api.call({
      'op': 'move',
      'path': entry.path,
      'target': directory.isEmpty ? '.' : directory,
    });
    widget.notify('已移动 ${entry.name}');
    tree.remove(entry.directory);
    tree.remove(directory);
    await navigate(directory);
    // 源目录通常属于另一个窗口，必须让它们一起刷新，否则那一行会一直留着。
    await announceDirectoriesChanged({
      entry.directory,
      directory,
    }, except: this);
  }

  /// 通知所有文件管理窗口：这些目录的内容变了。
  ///
  /// [except] 是已经自己刷新过的调用方。每个窗口只在正好显示或缓存了这些目录时
  /// 才重新读取，避免无关窗口发多余请求。
  static Future<void> announceDirectoriesChanged(
    Iterable<String> directories, {
    _FilesPanelState? except,
  }) async {
    final changed = Set<String>.from(directories);
    if (changed.isEmpty) return;
    for (final panel in [..._livePanels]) {
      if (identical(panel, except) || !panel.mounted) continue;
      await panel.refreshChangedDirectories(changed);
    }
  }

  /// 正在处理其它操作时，跨窗口刷新推迟到本轮操作结束后再做。
  final _pendingDirectories = <String>{};

  /// 其它窗口改动目录后：丢掉缓存，正在显示该目录时重新读取。
  Future<void> refreshChangedDirectories(Set<String> directories) async {
    if (!mounted) return;
    if (busy) {
      // 正在上传/删除时不要插队导航，等操作结束再刷新。
      _pendingDirectories.addAll(directories);
      return;
    }
    final showing = directories.contains(path);
    final cached = directories.where(tree.containsKey).toList();
    if (!showing && cached.isEmpty) return;
    setState(() {
      for (final dir in cached) {
        tree.remove(dir);
      }
    });
    if (!showing) return;
    try {
      await navigate(path);
    } catch (_) {
      // 目录已被删除或暂时读不到时保持现状，不打断用户当前操作。
    }
  }

  /// 拖出窗口后要下载到哪个本地目录。
  ///
  /// 默认是用户主目录下的 Downloads，可在空白处菜单里改。
  /// 当前配置的拖放下载目录（可能还没写入磁盘）。
  ///
  /// 沙盒里 `HOME` 指向容器目录，`$HOME/Downloads` 未必可写，所以真正的目录在
  /// [resolveDragOutDir] 里按「已配置 → 系统下载目录 → 应用文档目录」挑选。
  String get dragOutDir {
    final saved = _dragOutDir;
    if (saved != null && saved.isNotEmpty) return saved;
    return _fallbackDragOutDir ?? Directory.systemTemp.path;
  }

  /// 上次使用的下载目录：目录选择器出错时用它兜底。
  String? _lastDownloadDir;

  /// 本地浏览面板上次停留的目录（保存在 SharedPreferences）。
  String? _localDir;

  /// 用户显式选择的拖放下载目录（保存在 SharedPreferences）。
  String? _dragOutDir;

  /// 实际用过的可用目录，避免每次都探测。
  String? _fallbackDragOutDir;

  /// 取一个真正能写文件的下载目录。
  ///
  /// 顺序：已配置目录 → 上次成功的目录 → 系统下载目录 → 应用文档目录 → 临时目录。
  /// 每个候选都实际建目录并写一个探针文件来确认（沙盒里很多路径看着在但写不了）。
  Future<String> resolveDragOutDir() async {
    final configured = _dragOutDir;
    if (configured != null && configured.isNotEmpty) {
      if (_canWriteDirectory(configured)) return configured;
    }
    final cached = _fallbackDragOutDir;
    if (cached != null && _canWriteDirectory(cached)) return cached;
    for (final candidate in await _systemDownloadCandidates()) {
      if (_canWriteDirectory(candidate)) {
        _fallbackDragOutDir = candidate;
        return candidate;
      }
    }
    final temp = '${Directory.systemTemp.path}/xingxun-downloads';
    if (_canWriteDirectory(temp)) {
      _fallbackDragOutDir = temp;
      return temp;
    }
    throw StateError('找不到可写的下载目录，请在文件列表空白处右键「拖放下载目录…」选一个');
  }

  /// 系统提供的候选目录；平台通道不可用时直接跳过（不能让它卡住拖放）。
  Future<List<String>> _systemDownloadCandidates() async {
    final paths = <String>[];
    Future<void> probe(Future<Directory?> Function() read) async {
      try {
        final dir = await read().timeout(const Duration(seconds: 2));
        if (dir != null && dir.path.isNotEmpty) paths.add(dir.path);
      } catch (_) {
        // 没有权限或没有实现，换下一个候选。
      }
    }

    await probe(getDownloadsDirectory);
    await probe(getApplicationDocumentsDirectory);
    return paths;
  }

  static const _dragOutKey = 'files.dragOutDir';

  Future<void> loadDragOutDir() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_dragOutKey);
      if (mounted && saved != null && saved.isNotEmpty) {
        setState(() => _dragOutDir = saved);
      }
    } catch (_) {
      // 读不到就继续用默认的 ~/Downloads。
    }
  }

  Future<void> chooseDragOutDir() async {
    final picked = await FilePicker.pickDirectory(dialogTitle: '拖放下载保存到');
    if (picked == null) return;
    final path = localPathFrom(picked);
    setState(() => _dragOutDir = path);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_dragOutKey, path);
    } catch (_) {
      // 存不下也不影响本次使用。
    }
    widget.notify('拖放下载目录已改为 ${picked.toFilePath()}');
  }

  /// 拖出窗口时自动下载的条目：拖的是已选中的一项就带上整批选中项。
  List<Map<String, dynamic>> dragOutItems(String name, String kind) =>
      selected.contains(name)
      ? rows
            .where(
              (e) =>
                  selected.contains(e['name']) &&
                  ['file', 'dir'].contains(e['kind']),
            )
            .map((e) => Map<String, dynamic>.from(e))
            .toList()
      : <Map<String, dynamic>>[
          {'name': name, 'kind': kind},
        ];

  /// 把条目拖出窗口后直接下载到本地目录（不再依赖原生拖放会话）。
  Future<void> dragOutDownload(String name, String kind) async {
    final items = dragOutItems(name, kind);
    if (items.isEmpty) return;
    String folder;
    try {
      folder = await resolveDragOutDir();
    } catch (error) {
      widget.notify('$error');
      return;
    }
    final hook = dragOutHandler;
    if (hook != null) {
      await hook(items, folder);
      return;
    }
    await startTransfer('下载', name, () => downloadInto(folder, items));
  }

  Widget movable(String dir, String name, String kind, Widget child) {
    // 正在重命名时不要拖动，否则双击会变成拖拽。
    if (!writable ||
        busy ||
        renaming != null ||
        (kind != 'file' && kind != 'dir')) {
      return child;
    }
    return Draggable<_DraggedEntry>(
      onDragUpdate: (event) => dragGlobal = event.globalPosition,
      onDragEnd: (details) {
        final point = dragGlobal;
        dragGlobal = null;
        // 被目录行或空白处接收了就只是内部移动；只有拖出窗口才算下载。
        if (details.wasAccepted || point == null) return;
        if ((Offset.zero & MediaQuery.sizeOf(context)).contains(point)) return;
        // 拖出下载在后台跑，不锁界面。
        unawaited(dragOutDownload(name, kind));
      },
      data: _DraggedEntry(
        directory: dir,
        name: name,
        kind: kind,
        path: join(dir, name),
      ),
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: _dragFeedback(name, kind),
      childWhenDragging: Opacity(opacity: 0.4, child: child),
      child: child,
    );
  }

  Widget _dragFeedback(String name, String kind) => Material(
    color: Colors.transparent,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFDCE2EC)),
        boxShadow: const [BoxShadow(color: Color(0x22162744), blurRadius: 10)],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          entryIcon(name, kind),
          const SizedBox(width: 6),
          Text(name, style: const TextStyle(fontSize: 12, color: ink)),
        ],
      ),
    ),
  );

  /// 行操作菜单：行尾 ⋮ 与鼠标右键共用一份，避免两处走样。
  /// 行右键菜单；[icon] 为 true 时带上图标（工具栏「更多操作」用）。
  List<MacMenuEntry<String>> rowMenuItems({
    required bool file,
    required bool dir,
    required bool editable,
    required String name,
    bool icon = false,
  }) => [
    if (file)
      MacMenuEntry<String>.item(
        '预览',
        value: 'preview',
        icon: icon ? Icons.visibility_outlined : null,
      ),
    if (file && isArchiveName(name))
      MacMenuEntry<String>.item(
        '解压到…',
        value: 'extract',
        icon: icon ? Icons.unarchive_outlined : null,
      ),
    if (file && excelExtension.contains(extensionOf(name)))
      MacMenuEntry<String>.item(
        '编辑表格',
        value: 'sheet',
        icon: icon ? Icons.table_chart_outlined : null,
      ),
    if (editable) ...[
      MacMenuEntry<String>.item(
        '编辑文本',
        value: 'edit',
        icon: icon ? Icons.edit_outlined : null,
      ),
      MacMenuEntry<String>.item(
        '追加文本',
        value: 'append',
        icon: icon ? Icons.playlist_add : null,
      ),
    ],
    if (file || dir)
      MacMenuEntry<String>.item(
        '重命名',
        value: 'rename',
        icon: icon ? Icons.drive_file_rename_outline : null,
      ),
    MacMenuEntry<String>.divider(),
    MacMenuEntry<String>.item(
      '复制到本机',
      value: 'copy-local',
      icon: icon ? Icons.copy_all_outlined : null,
    ),
    MacMenuEntry<String>.item(
      '下载',
      value: 'download',
      icon: icon ? Icons.download_outlined : null,
    ),
    MacMenuEntry<String>.item(
      '删除',
      value: 'delete',
      icon: icon ? Icons.delete_outline : null,
    ),
  ];

  Future<void> rowAction(
    String action,
    Map<String, dynamic> row,
    String name,
  ) async {
    switch (action) {
      case 'preview':
        await preview(name);
      case 'extract':
        await extract(name);
      case 'sheet':
        await openSpreadsheet(name);
      case 'edit':
        await edit(name, false);
      case 'append':
        await edit(name, true);
      case 'rename':
        await rename(name);
      case 'copy-local':
        await copyForLocalPaste([row]);
      case 'download':
        await download([row]);
      default:
        await remove([row]);
    }
  }

  /// 右键上下文菜单。
  Future<void> showRowMenu(
    Offset globalPosition,
    Map<String, dynamic> row,
    String name, {
    required String parent,
    required bool file,
    required bool dir,
    required bool editable,
  }) async {
    if (relativeToWorkspace(parent) == null || busy) return;
    final picked = await showMacMenu<String>(
      context: context,
      position: globalPosition,
      entries: rowMenuItems(
        file: file,
        dir: dir,
        editable: editable,
        name: name,
      ),
    );
    if (picked == null || !mounted) return;
    await run(() async {
      if (picked == 'delete') {
        await remove([row], parent: parent);
        return;
      }
      if (path != parent) await navigate(parent);
      await rowAction(picked, row, name);
    });
  }

  // Native drop listeners can fire for offstage widgets. Resolve the painted
  // row at release time, including clipping and scrolling, before uploading.
  String? directoryAt(Offset point) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      point,
      View.of(context).viewId,
    );
    for (final entry in result.path) {
      final node = entry.target;
      if (node is RenderMetaData) {
        final data = node.metaData;
        if (data case (
          owner: final _FilesPanelState owner,
          directory: final String directory,
        )) {
          return identical(owner, this) ? directory : null;
        }
      }
    }
    return null;
  }

  Widget dropSurface(Widget child) {
    void highlight(String? dir) {
      if (hoveredDirectory != dir) setState(() => hoveredDirectory = dir);
    }

    void hover(DropEventDetails e) {
      final dir = directoryAt(e.globalPosition);
      highlight(dir != null && relativeToWorkspace(dir) != null ? dir : null);
    }

    return DropTarget(
      enable: !busy,
      onDragEntered: hover,
      onDragUpdated: hover,
      onDragExited: (_) => highlight(null),
      onDragDone: (event) {
        final target = directoryAt(event.globalPosition);
        highlight(null);
        if (target != null) {
          unawaited(
            startTransfer(
              '上传',
              '拖放的文件',
              () => _withDroppedFiles(
                event,
                (paths) => uploadPaths(paths, destination: target),
              ),
            ),
          );
        }
      },
      child: MetaData(
        metaData: (owner: this, directory: path),
        behavior: HitTestBehavior.opaque,
        child: child,
      ),
    );
  }

  Future<void> uploadPaths(
    Iterable<String> paths, {
    String? destination,
  }) async {
    final directory = destination ?? path;
    final base = relativeToWorkspace(directory);
    if (base == null) throw StateError('所选目录不在可写工作区内：/$directory');
    try {
      for (final local in paths) {
        await upload(local, base);
      }
      if (mounted && !cancelled && destination != null) {
        await navigate(directory);
      }
    } finally {
      if (mounted && !cancelled) {
        if (directory == path) {
          await navigate(path);
        } else {
          final list = await entries(directory, browse: true);
          check();
          setState(() {
            tree[directory] = list;
            expanded.add(directory);
          });
        }
        await announceDirectoriesChanged({directory}, except: this);
      }
    }
  }

  /// 打开本地文件浏览面板：和远程当前目录互相拷贝。
  Future<void> openLocalBrowser() async {
    if (!mounted) return;
    final remote = rows.where((r) => selected.contains(r['name'])).toList();
    var start = _localDir;
    if (start == null || start.isEmpty || !Directory(start).existsSync()) {
      try {
        start = (await getDownloadsDirectory())?.path;
      } catch (_) {
        start = null;
      }
      start ??= (await getApplicationDocumentsDirectory()).path;
    }
    if (!mounted) return;
    await showMacDialog<void>(
      context: context,
      builder: (_) => LocalBrowserPanel(
        initialDirectory: start!,
        remoteCount: remote.length,
        onDirectoryChanged: (dir) {
          _localDir = dir;
          unawaited(_saveLocalDir(dir));
        },
        onUpload: (paths) async {
          await uploadPaths(paths, destination: path);
        },
        onDownloadHere: (dir) async {
          final items = remote.isEmpty
              ? <Map<String, dynamic>>[
                  for (final name in selected)
                    rows.firstWhere(
                      (r) => r['name'] == name,
                      orElse: () => <String, dynamic>{
                        'name': name,
                        'kind': 'file',
                      },
                    ),
                ]
              : remote;
          if (items.isEmpty) return;
          await startTransfer(
            '下载',
            items.length == 1
                ? items.first['name'] as String
                : '${items.length} 个条目',
            () => downloadInto(dir, items),
          );
        },
      ),
    );
  }

  static const _localDirKey = 'files.localDir';

  Future<void> _saveLocalDir(String dir) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_localDirKey, dir);
    } catch (_) {
      // 记不住也不影响使用。
    }
  }

  Future<void> loadLocalDir() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_localDirKey);
      if (saved != null && saved.isNotEmpty) _localDir = saved;
    } catch (_) {
      // 读不到就用默认下载目录。
    }
  }

  /// 后台传输条：显示进度但**不挡操作**，可以边传边干别的。
  Widget _transfersStrip() => Container(
    key: const ValueKey('file-transfers'),
    padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
    decoration: const BoxDecoration(
      color: Color(0xFFF1F6FF),
      border: Border(bottom: BorderSide(color: Color(0xFFDCE6F5))),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final task in transfers)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Icon(
                  task.direction == '上传'
                      ? Icons.upload_outlined
                      : Icons.download_outlined,
                  size: 14,
                  color: brandBlue,
                ),
                const SizedBox(width: 6),
                SizedBox(
                  width: 92,
                  child: Text(
                    task.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: task.fraction ?? 0,
                      minHeight: 5,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 54,
                  child: Text(
                    task.cancelled
                        ? '已取消'
                        : task.finished
                        ? (task.error == null ? '完成' : '失败')
                        : '${((task.fraction ?? 0) * 100).toStringAsFixed(0)}%',
                    style: const TextStyle(fontSize: 11, color: muted),
                  ),
                ),
                if (!task.finished && !task.cancelled)
                  TextButton(
                    onPressed: () => setState(() => task.cancelled = true),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 24),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    child: const _UiLabel('取消'),
                  )
                else
                  IconButton(
                    tooltip: _ui(context, '移除'),
                    onPressed: () => setState(() => transfers.remove(task)),
                    icon: const Icon(Icons.close, size: 13),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 24,
                      height: 24,
                    ),
                  ),
              ],
            ),
          ),
      ],
    ),
  );

  Future<void> pickUpload(bool folder) async {
    if (busy) return;
    if (folder) {
      final dir = await FilePicker.pickDirectory();
      if (dir == null || !mounted) return;
      final path = localPathFrom(dir);
      await startTransfer('上传', basename(path), () => uploadPaths([path]));
    } else {
      final files = await FilePicker.pickFiles();
      if (!mounted || files.isEmpty) return;
      final paths = files.map((f) => f.path!).toList();
      await startTransfer(
        '上传',
        paths.length == 1 ? basename(paths.first) : '${paths.length} 个文件',
        () => uploadPaths(paths),
      );
    }
  }

  Future<void> readChunks(
    String target,
    void Function(Uint8List) write, {
    int? limit,
  }) async {
    final transfer = _FileTransfer(widget.api, {
      'direction': 'download',
      'path': target,
    });
    var offset = 0;
    String? version;
    while (true) {
      check();
      final reply = await transfer.download(offset);
      final total = reply.total;
      if (limit != null && total > limit) {
        throw StateError('文件超过 ${limit ~/ (1024 * 1024)} MiB');
      }
      version ??= reply.version;
      if (version != reply.version) throw StateError('文件已更改，请重新下载');
      final bytes = reply.bytes;
      if (bytes.length != min(chunk, total - offset)) {
        throw StateError('下载分块不完整');
      }
      write(bytes);
      offset += bytes.length;
      status('读取 $target', total == 0 ? 1 : offset / total);
      if (offset == total) return;
    }
  }

  Future<void> fetchItem(
    Map<String, dynamic> item,
    String base,
    Directory dest,
  ) async {
    check();
    final name = item['name'] as String;
    valid(name);
    final target = join(base, name), local = '${dest.path}/$name';
    if (item['kind'] == 'dir') {
      final sub = await Directory(local).create();
      for (final child in await entries(target)) {
        await fetchItem(child, target, sub);
      }
      return;
    }
    if (item['kind'] != 'file') return;
    final timer = Stopwatch()..start();
    status('下载 $name   0%   —', 0);
    final transfer = _FileTransfer(widget.api, {
      'direction': 'download',
      'path': target,
    });
    final first = await transfer.download(0, probe: true);
    final total = first.total, version = first.version;
    final tag = sha256.convert(
      utf8.encode(
        jsonEncode([widget.api.profile.origin, target, total, version]),
      ),
    );
    final cacheDirectory = await getApplicationCacheDirectory();
    await cacheDirectory.create(recursive: true);
    final cache = File('${cacheDirectory.path}/download-$tag.part');
    final file = await cache.open(mode: FileMode.append);
    final task = record('下载', target, total);
    var received = await file.length();
    try {
      if (received > total || (received != total && received % chunk != 0)) {
        await file.truncate(0);
        await file.setPosition(0);
        received = 0;
      }
      final start = received;
      transferStatus('下载 $name', received, total, start, timer);
      await journal(task, received, '传输中');
      while (received < total) {
        check();
        final reply = await transfer.download(received);
        if (reply.version != version || reply.total != total) {
          throw StateError('源文件已更改，请重新下载');
        }
        final bytes = reply.bytes;
        if (bytes.length != min(chunk, total - received)) {
          throw StateError('下载分块不完整');
        }
        await file.writeFrom(bytes);
        received += bytes.length;
        transferStatus('下载 $name', received, total, start, timer);
      }
      check();
      await file.flush();
      await cache.copy(local);
      await journal(task, received, '已完成');
    } catch (_) {
      if (mounted) await journal(task, received, '待续传');
      rethrow;
    } finally {
      await file.close();
    }
    await cache.delete();
  }

  Future<void> copyForLocalPaste(List<Map<String, dynamic>> items) async {
    if (items.isEmpty) return;
    final base = relative;
    if (base == null) throw StateError('当前目录不可复制');
    final root = await getApplicationCacheDirectory();
    final folder = await Directory('${root.path}/clipboard')
        .create(recursive: true);
    final staged = await folder.createTemp('files-');
    var published = false;
    try {
      for (final item in items) {
        await fetchItem(item, base, staged);
      }
      check();
      final paths = [
        for (final item in items) '${staged.path}/${item['name']}',
      ];
      if (!await Pasteboard.writeFiles(paths)) throw StateError('写入系统文件剪贴板失败');
      published = true;
      if (mounted) widget.notify('已下载并复制 ${items.length} 项，可在 Finder 中粘贴');
    } finally {
      if (!published) await staged.delete(recursive: true);
    }
  }

  Future<void> download(List<Map<String, dynamic>> items) async {
    // 下载现在跑在后台任务里，不需要等界面的 busy 结束；
    // 但必须确认当前目录在可写工作区内，否则提示而不是静默返回。
    if (items.isEmpty) return;
    if (relative == null) {
      widget.notify('当前目录不在可写工作区内，无法下载');
      return;
    }
    final label = items.length == 1
        ? items.first['name'] as String
        : '${items.length} 个条目';
    String? folder;
    try {
      final dest = await FilePicker.pickDirectory(dialogTitle: '选择下载位置');
      if (!mounted) return;
      if (dest != null) folder = localPathFrom(dest);
    } catch (error) {
      // 选择器出错时退回到上次用过的下载目录，仍然把东西下下来。
      folder = _lastDownloadDir;
      if (folder == null) {
        reportTransferFailure('下载', label, error);
        return;
      }
      widget.notify('目录选择失败，已改用 $folder');
    }
    if (folder == null || folder.isEmpty) return; // 用户取消
    final target = folder;
    _lastDownloadDir = target;
    await startTransfer('下载', label, () => downloadInto(target, items));
  }

  /// 把失败直接显示在传输条上（同时提示一次）。
  void reportTransferFailure(String direction, String label, Object error) {
    final message = error.toString().replaceFirst('Bad state: ', '');
    if (!mounted) return;
    setState(() {
      transfers.add(
        FileTransferTask(label: label, direction: direction)
          ..finished = true
          ..error = message,
      );
    });
    widget.notify('$direction $label 失败：$message');
  }

  /// 下载条目到指定目录；目标目录不存在时自动创建，同名文件自动改名。
  Future<void> downloadInto(
    String folder,
    List<Map<String, dynamic>> items,
  ) async {
    final base = relative;
    if (base == null) throw StateError('当前目录不在可写工作区内，无法下载');
    if (items.isEmpty) return;
    final dest = Directory(folder);
    try {
      if (!await dest.exists()) await dest.create(recursive: true);
    } on FileSystemException catch (error) {
      throw StateError(
        '无法写入 $folder（${error.osError?.message ?? error.message}），'
        '请在文件列表空白处右键「拖放下载目录…」选择其它目录',
      );
    }
    final single = items.length == 1 && items.first['kind'] == 'file';
    final raw = single
        ? items.first['name'] as String
        : items.length == 1
        ? "${items.first['name']}.tar"
        : '所选文件.tar';
    valid(raw);
    final name = await availableName(dest.path, raw);
    final out = File('${dest.path}/$name');
    final Directory temp;
    try {
      temp = await dest.createTemp('.xingxun-');
    } on FileSystemException catch (error) {
      throw StateError(
        '无法在 $folder 建临时目录（${error.osError?.message ?? error.message}），'
        '请在文件列表空白处右键「拖放下载目录…」选择其它目录',
      );
    }
    try {
      final data = await Directory('${temp.path}/data').create();
      for (final item in items) {
        await fetchItem(item, base, data);
      }
      final staged = single
          ? File('${data.path}/${items.first['name']}')
          : File('${temp.path}/archive.tar');
      if (!single) {
        status('正在创建归档');
        final encoder = TarFileEncoder()..create(staged.path);
        try {
          await encoder.addDirectory(
            data,
            includeDirName: false,
            followLinks: false,
          );
        } finally {
          await encoder.close();
        }
      }
      check();
      await staged.rename(out.path);
      widget.notify('已下载 $name 到 ${dest.path}');
    } finally {
      await temp.delete(recursive: true);
    }
  }

  /// 按当前排序列排序后的目录项。
  List<Map<String, dynamic>> get sortedRows {
    final list = [...rows];
    String name(Map<String, dynamic> row) => '${row['name']}'.toLowerCase();
    list.sort((a, b) {
      final result = switch (sortColumn) {
        1 => ((a['bytes'] as num?) ?? -1).compareTo((b['bytes'] as num?) ?? -1),
        2 => '${a['permissions'] ?? ''}'.compareTo('${b['permissions'] ?? ''}'),
        3 => ((a['modified'] as num?) ?? 0).compareTo(
          (b['modified'] as num?) ?? 0,
        ),
        _ => name(a).compareTo(name(b)),
      };
      if (result != 0) return sortAscending ? result : -result;
      return name(a).compareTo(name(b));
    });
    return list;
  }

  /// 是否处于「扩展选择」状态：按住 ⌘ / Ctrl / Shift 时点行只选不打开。
  bool get modifyingSelection =>
      HardwareKeyboard.instance.isMetaPressed ||
      HardwareKeyboard.instance.isControlPressed ||
      HardwareKeyboard.instance.isShiftPressed;

  /// 选中一个条目；[toggle] 是复选框的勾选语义，Shift 点击按区间选择。
  void selectEntry(String name, {bool toggle = false}) {
    final list = sortedRows.map((e) => e['name'] as String).toList();
    final keyboard = HardwareKeyboard.instance;
    setState(() {
      if (toggle || keyboard.isMetaPressed || keyboard.isControlPressed) {
        if (!selected.remove(name)) selected.add(name);
      } else {
        final anchor = selectionAnchor;
        final from = anchor == null ? -1 : list.indexOf(anchor);
        final to = list.indexOf(name);
        if (keyboard.isShiftPressed && from >= 0 && to >= 0) {
          selected.addAll(list.sublist(min(from, to), max(from, to) + 1));
        } else {
          selected
            ..clear()
            ..add(name);
        }
      }
      selectionAnchor = name;
    });
  }

  /// 列头单元格：点击切换排序列，再点切换升降序。
  Widget headerCell(String label, int? column, {double? width}) {
    final active = column != null && sortColumn == column;
    final content = InkWell(
      onTap: column == null
          ? null
          : () => setState(() {
              if (sortColumn == column) {
                sortAscending = !sortAscending;
              } else {
                sortColumn = column;
                sortAscending = true;
              }
            }),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Theme.of(context).colorScheme.onSurface
                      .withValues(alpha: active ? .8 : .45),
                ),
              ),
            ),
            if (active) ...[
              const SizedBox(width: 2),
              Icon(
                sortAscending ? Icons.arrow_upward : Icons.arrow_downward,
                size: 12,
                color: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: .6),
              ),
            ],
          ],
        ),
      ),
    );
    return width == null ? content : SizedBox(width: width, child: content);
  }

  /// 列表视图的标题栏，列宽与数据行保持一致。
  Widget listHeader(
    List<Map<String, dynamic>> eligible,
    double width,
  ) => Container(
    height: 34,
    padding: const EdgeInsets.symmetric(horizontal: 16),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface,
      border: Border(
        bottom: BorderSide(
          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .08),
        ),
      ),
    ),
    child: Row(
      children: [
        SizedBox(
          width: 40,
          child: Checkbox(
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            value: eligible.isNotEmpty && selected.length == eligible.length,
            onChanged: busy || !writable
                ? null
                : (v) => setState(() {
                    selected.clear();
                    if (v == true) {
                      selected.addAll(eligible.map((e) => e['name'] as String));
                    }
                  }),
          ),
        ),
        // 行首有复选框（40）和文件图标（24+8），这里补齐让标题与文件名对齐。
        const SizedBox(width: 8 + 24 + 8),
        Expanded(child: headerCell('名称', 0)),
        SizedBox(width: width * .065, child: headerCell('类型', null)),
        SizedBox(width: width * .11, child: headerCell('大小', 1)),
        SizedBox(width: width * .115, child: headerCell('读写权限', 2)),
        SizedBox(width: max(140, width * .21), child: headerCell('修改时间', 3)),
        SizedBox(
          width: 36 + 5 + 35 + 5 + 35 + max(0, width * .17 - 116),
          child: headerCell('操作', null),
        ),
      ],
    ),
  );

  /// 图标视图：每个格子都能拖动和接收拖放。
  Widget iconGrid(List<Map<String, dynamic>> items) => GridView.builder(
    padding: const EdgeInsets.all(12),
    itemCount: items.length,
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 164,
      mainAxisExtent: 150,
      crossAxisSpacing: 8,
      mainAxisSpacing: 8,
    ),
    itemBuilder: (_, i) {
      final row = items[i],
          name = row['name'] as String,
          dir = row['kind'] == 'dir';
      final picked = selected.contains(name);
      return KeyedSubtree(
        key: _rowKey(name),
        child: dropRow(
          dir ? join(path, name) : path,
          Listener(
            onPointerDown: busy || !writable
                ? null
                : (event) {
                    if (event.buttons != 1) return;
                    pressedWasSelected =
                        selected.length == 1 && selected.contains(name);
                    selectEntry(name);
                  },
            child: InkWell(
              onTap: busy || !writable
                  ? null
                  : () {
                      if (pressedWasSelected) {
                        pressedWasSelected = false;
                        startRename(name);
                        return;
                      }
                      selectEntry(name);
                    },
              // 双击打开；单击已选中的再进入重命名。
              onDoubleTap: writable && !busy
                  ? () => run(() => openEntry(row, name))
                  : null,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                decoration: BoxDecoration(
                  color: picked ? paleBlue : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                padding: const EdgeInsets.all(8),
                child: Column(
                  children: [
                    Expanded(
                      child: Center(
                        child: entryIcon(name, row['kind'], size: 56),
                      ),
                    ),
                    const SizedBox(height: 6),
                    fileName(name, style: const TextStyle(fontSize: 12)),
                    if (!dir)
                      Text(
                        _formatSize(row['bytes']),
                        maxLines: 1,
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                  ],
                ),
              ),
            ),
          ),
          folder: dir,
          entry: row,
          sourceDir: path,
        ),
      );
    },
  );

  /// 服务端绝对路径：`home` 是 `home_label`（绝对路径），`path` 相对它。
  String absolute(String relative) =>
      home.startsWith('/') ? join(home, relative) : relative;

  /// 解压归档到指定目录（在目标主机后台执行，客户端轮询进度）。
  Future<void> extract(String name) async {
    valid(name);
    await extractArchive(
      api: widget.api,
      context: context,
      archivePath: absolute(join(path, name)),
      notify: widget.notify,
      refresh: () => navigate(path),
    );
  }

  /// 把系统剪贴板里的文件（或文件夹）上传到当前目录。
  Future<void> pasteFromClipboard() async {
    if (busy) return;
    if (relative == null) {
      widget.notify('当前目录不在可写工作区内，无法粘贴上传');
      return;
    }
    List<String> clipboard;
    try {
      clipboard = await readClipboardPaths();
    } catch (error) {
      widget.notify('读取剪贴板失败：$error');
      return;
    }
    final paths = await existingLocalPaths(clipboard);
    if (paths.isEmpty) {
      widget.notify(clipboard.isEmpty ? '剪贴板里没有可上传的文件' : '剪贴板里的文件不存在或无法读取');
      return;
    }
    await startTransfer(
      '上传',
      paths.length == 1 ? basename(paths.first) : '${paths.length} 个条目',
      () => uploadPaths(paths),
    );
  }

  /// 文件列表区域的快捷键：
  ///
  ///  * 回车：打开选中的唯一一项（目录进入、表格进表格编辑器、压缩包解压、其它预览）
  ///  * ⌘C / Ctrl+C：把选中项下载后写入本地文件剪贴板
  ///  * ⌘V / Ctrl+V：粘贴上传
  ///
  /// 只在列表子树内生效，文本框里的复制粘贴不受影响。
  KeyEventResult handleListKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed) return KeyEventResult.ignored;
    final plain =
        !keyboard.isMetaPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isShiftPressed;
    if (plain &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      if (renaming != null || selected.length != 1) {
        return KeyEventResult.ignored;
      }
      final name = selected.single;
      final row = rows.where((e) => e['name'] == name).firstOrNull;
      if (row == null) return KeyEventResult.ignored;
      run(() => openEntry(row, name));
      return KeyEventResult.handled;
    }
    if (!keyboard.isMetaPressed && !keyboard.isControlPressed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyV) {
      if (keyboard.isShiftPressed) return KeyEventResult.ignored;
      pasteFromClipboard();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyC) {
      final items = rows
          .where(
            (e) =>
                selected.contains(e['name']) &&
                ['file', 'dir'].contains(e['kind']),
          )
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      if (items.isEmpty) return KeyEventResult.ignored;
      run(() => copyForLocalPaste(items));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 可以用内置表格编辑器打开的后缀。
  static const excelExtension = {'xlsx', 'xlsm'};

  /// 打开 xlsx：解析后交给表格窗口，保存时用服务端 `save` 覆盖原文件。
  Future<void> openSpreadsheet(String name) async {
    valid(name);
    final target = join(relative!, name);
    if (extensionOf(name) == 'xls') {
      widget.notify('旧版 .xls 格式不支持，请先在 Excel 里另存为 .xlsx');
      return;
    }
    final raw = await readWhole(target, textEditLimit);
    if (raw == null) {
      widget.notify('表格超过 4 MiB，请下载后本地编辑');
      return;
    }
    if (!mounted) return;
    var saved = raw;
    _openFloatingEditor(
      context,
      (_, close) => ExcelEditorWindow(
        onClose: close,
        name: name,
        path: join(home, target),
        bytes: raw,
        onSave: (bytes) async {
          await widget.api.call({
            'op': 'save',
            'path': target,
            'original': sha256.convert(saved).toString(),
            'data': base64Encode(bytes),
          });
          saved = bytes;
          if (mounted) widget.notify('已保存 $name');
        },
      ),
      title: name,
      iconAsset: 'assets/macos-icons/excel.png',
    );
    if (mounted) {
      setState(() {
        busy = false;
        activity = '';
      });
    }
  }

  Future<void> preview(String name) async {
    valid(name);
    final target = join(relative!, name);
    if (videoFileExtensions.contains(extensionOf(name))) {
      setState(() {
        busy = false;
        activity = '';
      });
      _openFloatingEditor(
        context,
        (_, close) => VideoReaderWindow(
          name: name,
          path: join(home, target),
          api: widget.api,
          target: target,
          onClose: close,
        ),
        title: name,
        iconAsset: 'assets/macos-icons/video.png',
      );
      return;
    }
    if (extensionOf(name) == 'pdf') {
      final raw = await readWhole(target, 128 * 1024 * 1024);
      if (!mounted) return;
      if (raw == null) {
        await showFileWindow(
          '查看 $name',
          (_) => FileUnsupportedWindow(
            name: name,
            path: join(home, target),
            reason: 'PDF 超过 128 MiB，请下载后在本地查看。',
          ),
        );
        return;
      }
      setState(() {
        busy = false;
        activity = '';
      });
      _openFloatingEditor(
        context,
        (_, close) => PdfReaderWindow(
          name: name,
          path: join(home, target),
          bytes: raw,
          onClose: close,
        ),
        title: name,
        iconAsset: 'assets/macos-icons/pdf.png',
      );
      return;
    }
    // 图片：用同一套 mac 窗体查看，不再依赖系统预览。
    if (imageFileExtensions.contains(extensionOf(name))) {
      final raw = await readWhole(target, 128 * 1024 * 1024);
      if (raw == null) {
        await showFileWindow(
          '查看 $name',
          (_) => FileUnsupportedWindow(
            name: name,
            path: join(home, target),
            reason: '图片超过 128 MiB，请下载后在本地查看。',
          ),
        );
        return;
      }
      if (!mounted) return;
      setState(() {
        busy = false;
        activity = '';
      });
      openImageFileWindow(
        context,
        name: name,
        path: join(home, target),
        bytes: raw,
      );
      return;
    }
    // 表格文件用内置的 xlsx 编辑器打开（可查看、改单元格并保存回去）。
    if (excelExtension.contains(extensionOf(name))) {
      await openSpreadsheet(name);
      return;
    }
    // 文本和代码文件在本机代码编辑器里打开。
    if (!binaryName(name)) {
      final raw = await readText(target);
      final content = raw == null ? null : decodeText(raw);
      if (raw != null && content != null) {
        await showEditor(
          name: name,
          target: target,
          original: raw,
          initialText: content,
        );
        return;
      }
    }
    // 其余类型交给系统原生预览；不可用时给出说明窗口。
    if (Platform.isMacOS) {
      final bytes = BytesBuilder(copy: false);
      await readChunks(target, bytes.add, limit: 128 * 1024 * 1024);
      final data = bytes.takeBytes();
      check();
      final dir = await Directory.systemTemp.createTemp('xingxun-preview-');
      try {
        final f = await File('${dir.path}/$name').writeAsBytes(data);
        await const MethodChannel('xingxun/preview')
            .invokeMethod('open', f.path);
      } finally {
        await dir.delete(recursive: true);
      }
      return;
    }
    await showFileWindow(
      '查看 $name',
      (_) => FileUnsupportedWindow(name: name, path: join(home, target)),
    );
  }

  Widget entryIcon(
    String name,
    String kind, {
    bool open = false,
    double size = 24,
  }) {
    if (kind == 'dir') {
      return Image.asset(
        'assets/macos-icons/folder.png',
        width: size,
        height: size,
        semanticLabel: _ui(context, '目录'),
      );
    }
    final lower = name.toLowerCase();
    final ext = lower.contains('.') ? lower.split('.').last : '';
    final (icon, label) = switch (ext) {
      'jpg' ||
      'jpeg' ||
      'png' ||
      'gif' ||
      'bmp' ||
      'webp' ||
      'svg' ||
      'heic' => (Icons.image_outlined, '图片'),
      'mp3' ||
      'wav' ||
      'flac' ||
      'aac' ||
      'ogg' ||
      'm4a' => (Icons.audiotrack, '音频'),
      'mp4' ||
      'mov' ||
      'mkv' ||
      'avi' ||
      'webm' => (Icons.movie_outlined, '视频'),
      'pdf' => (Icons.picture_as_pdf, 'PDF'),
      'xls' || 'xlsx' || 'csv' || 'ods' => (Icons.table_chart_outlined, '表格'),
      'ppt' || 'pptx' || 'odp' => (Icons.slideshow, '演示文稿'),
      'doc' ||
      'docx' ||
      'txt' ||
      'md' ||
      'rtf' ||
      'odt' => (Icons.description_outlined, '文档'),
      'tar' ||
      'zip' ||
      '7z' ||
      'gz' ||
      'rar' ||
      'xz' ||
      'bz2' ||
      'tgz' => (Icons.archive_outlined, '压缩包'),
      'sh' || 'bat' || 'ps1' || 'zsh' => (Icons.terminal, '脚本'),
      'db' || 'sqlite' || 'sqlite3' || 'sql' => (Icons.storage, '数据库'),
      'json' ||
      'yaml' ||
      'yml' ||
      'ini' ||
      'conf' ||
      'toml' ||
      'env' => (Icons.tune, '配置'),
      'dart' ||
      'py' ||
      'js' ||
      'ts' ||
      'rs' ||
      'go' ||
      'java' ||
      'c' ||
      'cpp' ||
      'h' ||
      'html' ||
      'css' ||
      'swift' ||
      'xml' => (Icons.code, '代码'),
      _ => (Icons.insert_drive_file_outlined, '文件'),
    };
    final asset = switch (ext) {
      // 具体到 Excel 的表格用 Excel 图标，其它表格（csv/ods）仍是 Numbers。
      'py' => 'python',
      'txt' => 'txt',
      'xls' || 'xlsx' => 'excel',
      _ => switch (label) {
        '文档' => 'text',
        '图片' => 'image',
        '音频' => 'audio',
        '视频' => 'video',
        'PDF' => 'pdf',
        '表格' => 'sheet',
        '演示文稿' => 'slides',
        '压缩包' => 'archive',
        '脚本' => 'shell',
        '数据库' => 'database',
        '配置' => 'config',
        '代码' => 'code',
        _ => 'file',
      },
    };
    return Image.asset(
      'assets/macos-icons/$asset.png',
      width: size,
      height: size,
      semanticLabel: label,
      errorBuilder: (_, _, _) => Icon(icon, size: size, color: muted),
    );
  }

  void transferStatus(
    String label,
    int done,
    int total,
    int start,
    Stopwatch timer,
  ) {
    final fraction = total == 0
        ? 1.0
        : (done / total).clamp(0.0, 1.0).toDouble();
    final bytesPerSecond =
        (done - start) * 1000000 / max(1, timer.elapsedMicroseconds);
    final speed = done == start
        ? '—'
        : '${_formatSize(bytesPerSecond.round())}/s';
    status(
      '$label   ${(fraction * 100).toStringAsFixed(1)}%   $speed',
      fraction,
    );
  }

  final locationFocus = FocusNode(debugLabel: 'file-path');
  final locationField = GlobalKey();
  bool completingPath = false;

  KeyEventResult pathCompletionKey(KeyEvent event) {
    if (!locationFocus.hasPrimaryFocus ||
        event.logicalKey != LogicalKeyboardKey.tab ||
        HardwareKeyboard.instance.isShiftPressed ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isAltPressed) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        !busy &&
        !completingPath &&
        location.value.composing.isCollapsed) {
      completePath();
    }
    return KeyEventResult.handled;
  }

  Future<void> completePath() async {
    completingPath = true;
    final snapshot = location.value;
    final caret = snapshot.selection.isValid
        ? snapshot.selection.start
        : snapshot.text.length;
    final before = snapshot.text.substring(0, caret);
    final slash = before.lastIndexOf('/');
    final prefix = slash < 0 ? '' : before.substring(0, slash + 1);
    final partial = before.substring(slash + 1);
    final candidates = <String>[];
    try {
      final base = prefix.isEmpty ? path : resolvePath(prefix);
      String? after;
      do {
        final page = await widget.api.call({
          'op': 'home',
          'path': base.isEmpty ? '.' : base,
          'after': after,
          'hide_hidden': false,
        });
        if (!mounted ||
            location.value != snapshot ||
            !locationFocus.hasPrimaryFocus) {
          return;
        }
        for (final item in page['entries']) {
          if (item['kind'] == 'dir' &&
              (item['name'] as String).startsWith(partial)) {
            candidates.add(item['name']);
          }
        }
        after = page['next'];
      } while (after != null);
      candidates.sort();
      if (candidates.isEmpty) {
        widget.notify('没有匹配的目录');
        return;
      }
      String? chosen = candidates.length == 1 ? candidates.single : null;
      if (chosen == null) {
        final box =
            locationField.currentContext?.findRenderObject() as RenderBox?;
        if (box == null) return;
        chosen = await showMacMenu<String>(
          context: context,
          position: box.localToGlobal(Offset(0, box.size.height)),
          entries: [
            for (final candidate in candidates)
              MacMenuEntry<String>.item('$candidate/', value: candidate),
          ],
        );
      }
      if (!mounted || chosen == null || location.value != snapshot) return;
      final completed = '$prefix$chosen/';
      location.value = TextEditingValue(
        text:
            completed +
            snapshot.text.substring(
              snapshot.selection.isValid ? snapshot.selection.end : caret,
            ),
        selection: TextSelection.collapsed(offset: completed.length),
      );
      locationFocus.requestFocus();
    } catch (e) {
      if (mounted) widget.notify('路径补全失败：$e');
    } finally {
      completingPath = false;
    }
  }

  final location = TextEditingController(text: '/');
  final searchBase = TextEditingController();
  final query = TextEditingController();
  bool? showTree;

  String resolvePath(String input) {
    var value = input.trim();
    if (value == home) return '';
    if (home != '/' && value.startsWith('$home/')) {
      value = value.substring(home.length);
    }
    final parts = value.startsWith('/') || path.isEmpty
        ? <String>[]
        : path.split('/');
    for (final part in value.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        valid(part);
        parts.add(part);
      }
    }
    return parts.join('/');
  }

  Future<void> searchFiles() async {
    final text = query.text.trim();
    if (text.isEmpty) return;
    final pattern = text.contains(RegExp(r'[*?]'))
        ? RegExp(
            '^${text.split('').map((c) => c == '*'
                ? '.*'
                : c == '?'
                ? '.'
                : RegExp.escape(c)).join()}\$',
            caseSensitive: false,
          )
        : RegExp(RegExp.escape(text), caseSensitive: false);
    final start = resolvePath(searchBase.text);
    final pending = [start];
    final found = <String>[];
    var skipped = 0, visited = 0;
    final timer = Stopwatch()..start();
    var limited = false;
    for (var i = 0; i < pending.length; i++) {
      check();
      final dir = pending[i];
      status('正在搜索 /$dir');
      try {
        for (final item in await entries(dir, browse: true)) {
          final name = item['name'] as String, full = join(dir, name);
          if (item['kind'] == 'dir') pending.add(full);
          if (item['kind'] == 'file' && pattern.hasMatch(name)) found.add(full);
          visited++;
          if (found.length >= 200 ||
              visited >= 20000 ||
              timer.elapsed.inSeconds >= 30) {
            limited = true;
            break;
          }
        }
      } catch (_) {
        check();
        if (i == 0) rethrow;
        skipped++;
      }
      if (limited) break;
    }
    check();
    if (!mounted) return;
    final result = await showMacDialog<String>(
      context: context,
      builder: (ctx) => MacDialog(
        title: Text('找到 ${found.length} 个文件'),
        content: SizedBox(
          width: 520,
          child: ListView(
            shrinkWrap: true,
            children: [
              if (limited) const _UiLabel('已达到搜索上限，可缩小搜索范围'),
              if (skipped > 0) Text('跳过 $skipped 个无法读取的目录'),
              for (final file in found)
                ListTile(
                  title: Text('/$file'),
                  onTap: () => Navigator.pop(ctx, file),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('关闭'),
          ),
        ],
      ),
    );
    if (result != null) {
      await navigate((result.split('/')..removeLast()).join('/'));
    }
  }

  Future<void> toggleHidden() async {
    final current = path;
    setState(() {
      hidden = !hidden;
      tree.clear();
    });
    await navigate('');
    var ancestor = '';
    for (final part in current.split('/').where((s) => s.isNotEmpty)) {
      ancestor = join(ancestor, part);
      await navigate(ancestor);
    }
  }

  Widget pathBar(List<String> crumbs) => SizedBox(
    height: 32,
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          Icon(
            Icons.folder_outlined,
            size: 15,
            color: Theme.of(context).hintColor,
          ),
          const SizedBox(width: 4),
          for (var i = 0; i <= crumbs.length; i++) ...[
            if (i > 0)
              Icon(
                Icons.chevron_right,
                size: 13,
                color: Theme.of(context).hintColor,
              ),
            TextButton(
              onPressed: busy
                  ? null
                  : () => run(() => navigate(crumbs.take(i).join('/'))),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 28),
                padding: const EdgeInsets.symmetric(horizontal: 5),
                foregroundColor: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: .65),
                textStyle: TextStyle(
                  fontSize: 11,
                  fontWeight: i == crumbs.length
                      ? FontWeight.w600
                      : FontWeight.w400,
                ),
              ),
              child: Text(i == 0 ? home : crumbs[i - 1]),
            ),
          ],
        ],
      ),
    ),
  );

  Widget tool(
    String label,
    IconData icon,
    VoidCallback? action, {
    Color? fill,
    bool danger = false,
    bool active = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = danger
        ? const Color(0xffd74b48)
        : colors.onSurface.withValues(alpha: .72);
    return Tooltip(
      message: label,
      child: OutlinedButton(
        onPressed: busy ? null : action,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(35, 32),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: fill == null ? fg : Colors.white,
          backgroundColor:
              fill ??
              (active
                  ? colors.onSurface.withValues(alpha: dark ? .16 : .09)
                  : Colors.transparent),
          disabledForegroundColor: colors.onSurface.withValues(alpha: .22),
          side: BorderSide.none,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        child: Icon(icon, size: 19, semanticLabel: label),
      ),
    );
  }

  Widget fileToolbar(List<Map<String, dynamic>> picked, bool treeVisible) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final foreground = theme.colorScheme.onSurface;
    final border = foreground.withValues(alpha: .07);
    Widget group(List<Widget> children) => Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: dark
            ? const Color(0xff39393b)
            : Colors.white.withValues(alpha: .92),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? .08 : .025),
            blurRadius: 12,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
    Widget field(
      TextEditingController controller,
      String hint,
      Future<void> Function() submit, {
      IconData? icon,
      Widget? suffix,
    }) => SizedBox(
      height: 34,
      child: TextField(
        key: identical(controller, location) ? locationField : null,
        focusNode: identical(controller, location) ? locationFocus : null,
        controller: controller,
        readOnly: busy,
        onSubmitted: (_) => run(submit),
        style: const TextStyle(fontSize: 12),
        decoration: InputDecoration(
          hintText: _ui(context, hint),
          hintStyle: TextStyle(
            color: foreground.withValues(alpha: .42),
            fontSize: 12,
          ),
          filled: true,
          fillColor: dark
              ? const Color(0xff353537)
              : Colors.white.withValues(alpha: .85),
          isDense: true,
          prefixIcon: icon == null
              ? null
              : Icon(icon, size: 17, color: foreground.withValues(alpha: .45)),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 34,
            minHeight: 30,
          ),
          suffixIcon: suffix,
          suffixIconConstraints: const BoxConstraints(
            minWidth: 32,
            minHeight: 30,
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 11,
            vertical: 9,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: border),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(
              color: brandBlue.withValues(alpha: .6),
              width: 2,
            ),
          ),
        ),
      ),
    );
    Future<void> go() => navigate(resolvePath(location.text));
    final more = MacMenuButton<String>(
      tooltip: _ui(context, '文件管理操作'),
      enabled: !busy,
      entries: () => const [
        MacMenuEntry.item(
          '本地文件',
          value: 'local',
          icon: Icons.folder_special_outlined,
        ),
        MacMenuEntry.item('传输记录', value: 'transfers', icon: Icons.history),
      ],
      onSelected: (value) {
        if (value == 'local') openLocalBrowser();
        if (value == 'transfers') run(records);
      },
      child: SizedBox(
        width: 35,
        height: 32,
        child: Icon(
          Icons.more_horiz,
          size: 22,
          color: foreground.withValues(alpha: .7),
        ),
      ),
    );
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: dark
              ? const [Color(0xff2c2c2e), Color(0xff262628)]
              : const [Color(0xfffafafa), Color(0xfff3f3f5)],
        ),
        border: Border(bottom: BorderSide(color: border)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 5),
      child: Column(
        children: [
          Row(
            children: [
              group([
                tool(
                  '上一级',
                  Icons.chevron_left,
                  path.isEmpty
                      ? null
                      : () => run(
                          () => navigate(
                            path
                                .split('/')
                                .take(path.split('/').length - 1)
                                .join('/'),
                          ),
                        ),
                ),
                tool('刷新', Icons.refresh, () => run(() => navigate(path))),
              ]),
              const SizedBox(width: 8),
              Expanded(
                flex: 4,
                child: field(
                  location,
                  '转到目录',
                  go,
                  icon: Icons.folder_outlined,
                  suffix: tool('转到目录', Icons.arrow_forward, () => run(go)),
                ),
              ),
              const SizedBox(width: 8),
              group([
                tool(
                  '列表视图',
                  Icons.view_list_outlined,
                  () => setState(() => iconView = false),
                  active: !iconView,
                ),
                tool(
                  '图标视图',
                  Icons.grid_view_outlined,
                  () => setState(() => iconView = true),
                  active: iconView,
                ),
              ]),
              const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: field(
                  searchBase,
                  '搜索路径，默认当前目录',
                  searchFiles,
                  icon: Icons.manage_search,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: field(
                  query,
                  '文件名，支持 * 和 ?',
                  searchFiles,
                  icon: Icons.search,
                  suffix: tool(
                    '查找文件',
                    Icons.arrow_forward,
                    () => run(searchFiles),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              group([
                tool(
                  '上传文件夹',
                  Icons.drive_folder_upload_outlined,
                  writable ? () => run(() => pickUpload(true)) : null,
                ),
                tool(
                  '目录树',
                  Icons.vertical_split_outlined,
                  () => setState(() => showTree = !treeVisible),
                  active: treeVisible,
                ),
                more,
              ]),
            ],
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(child: pathBar(path.isEmpty ? [] : path.split('/'))),
              const SizedBox(width: 8),
              Text(
                '已选 ${picked.length} 项',
                style: TextStyle(
                  color: foreground.withValues(alpha: .45),
                  fontSize: 11,
                ),
              ),
              const SizedBox(width: 7),
              tool(
                '下载所选',
                Icons.download_outlined,
                picked.isEmpty ? null : () => download(picked),
              ),
              tool(
                '删除所选',
                Icons.delete_outline,
                picked.isEmpty ? null : () => run(() => remove(picked)),
                danger: true,
              ),
              const SizedBox(width: 5),
              SizedBox(
                width: 28,
                height: 30,
                child: Checkbox(
                  value: hidden,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.compact,
                  onChanged: busy ? null : (_) => run(toggleHidden),
                ),
              ),
              Text(
                _ui(context, '显示隐藏项'),
                style: TextStyle(
                  fontSize: 11,
                  color: foreground.withValues(alpha: .58),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> refreshDirectoryTree() async {
    final refreshed = <String, List<Map<String, dynamic>>>{};
    Future<void> read(String directory) async {
      final items = await entries(directory, browse: true);
      refreshed[directory] = items;
      for (final item in items.where((e) => e['kind'] == 'dir')) {
        final child = join(directory, item['name']);
        if (expanded.contains(child)) await read(child);
      }
    }

    await read('');
    check();
    setState(() {
      tree.addAll(refreshed);
      selected.retainAll(rows.map((e) => e['name'] as String));
    });
  }

  List<Widget> branch(String dir, String label, int depth) {
    final open = expanded.contains(dir);
    final parent = dir.contains('/')
        ? dir.substring(0, dir.lastIndexOf('/'))
        : '';
    final active = dir == path;
    final node = Container(
      margin: EdgeInsets.only(left: min(depth, 7) * 12.0),
      height: 34,
      decoration: BoxDecoration(
        color: active
            ? Theme.of(context).colorScheme.onSurface.withValues(alpha: .08)
            : null,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 22,
            child: treeAction(
              open ? '折叠' : '展开',
              open ? Icons.arrow_drop_down : Icons.arrow_right,
              () async {
                if (open) {
                  setState(() => expanded.remove(dir));
                } else {
                  final list = await entries(dir, browse: true);
                  check();
                  setState(() {
                    expanded.add(dir);
                    tree[dir] = list;
                  });
                }
              },
            ),
          ),
          Expanded(
            child: InkWell(
              onTap: busy ? null : () => run(() => navigate(dir)),
              child: Row(
                children: [
                  entryIcon(label, 'dir', open: open),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Tooltip(
                      message: label,
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          color: Theme.of(context).colorScheme.onSurface
                              .withValues(alpha: active ? .9 : .7),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
    return [
      dropRow(
        dir,
        node,
        entry: dir.isEmpty ? null : {'name': label, 'kind': 'dir'},
        sourceDir: parent,
      ),
      if (open)
        for (final row in tree[dir] ?? [])
          if (row['kind'] == 'dir')
            ...branch(join(dir, row['name']), row['name'], depth + 1),
    ];
  }

  Widget treeAction(
    String label,
    IconData icon,
    Future<void> Function()? action, {
    bool selected = false,
  }) => IconButton(
    tooltip: _ui(context, label),
    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
    padding: EdgeInsets.zero,
    onPressed: busy || action == null ? null : () => run(action),
    icon: Icon(icon, size: 17, color: selected ? brandBlue : null),
  );

  List<Widget> playgroundEntries(String parent, int depth) {
    final items = [...?tree[parent]]
      ..sort((a, b) {
        final aDir = a['kind'] == 'dir', bDir = b['kind'] == 'dir';
        if (aDir != bDir) return aDir ? -1 : 1;
        return (a['name'] as String).toLowerCase().compareTo(
          (b['name'] as String).toLowerCase(),
        );
      });
    return [
      for (final row in items.where(
        (r) => r['kind'] == 'dir' || r['kind'] == 'file',
      ))
        ...playgroundItem(parent, row, depth),
    ];
  }

  List<Widget> playgroundItem(
    String parent,
    Map<String, dynamic> row,
    int depth,
  ) {
    final name = row['name'] as String, full = join(parent, name);
    final dir = row['kind'] == 'dir', open = expanded.contains(full);
    final root = workspace;
    final writable =
        root != null &&
        (root.isEmpty || parent == root || parent.startsWith('$root/'));
    Future<void> act(String action) async {
      if (action == 'insert') {
        widget.insertPath!(full);
        return;
      }
      if (action == 'expand') {
        if (open) {
          setState(() => expanded.remove(full));
          return;
        }
        final list = await entries(full, browse: true);
        check();
        setState(() {
          tree[full] = list;
          expanded.add(full);
        });
        return;
      }
      if (action == 'enter') {
        await navigate(full);
        return;
      }
      if (action == 'delete') {
        await remove([row], parent: parent);
        return;
      }
      // File operations resolve names against the active directory.
      if (parent != path) await navigate(parent);
      switch (action) {
        case 'preview':
          await preview(name);
        case 'edit':
          await edit(name, false);
        case 'download':
          await download([row]);
      }
    }

    return [
      dropRow(
        dir ? full : parent,
        Padding(
          padding: EdgeInsets.only(left: min(depth, 5) * 10.0),
          child: Row(
            children: [
              if (dir)
                IconButton(
                  tooltip: open ? '折叠目录' : '展开目录',
                  onPressed: busy ? null : () => run(() => act('expand')),
                  constraints: const BoxConstraints.tightFor(
                    width: 24,
                    height: 32,
                  ),
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    open ? Icons.expand_more : Icons.chevron_right,
                    size: 16,
                    color: muted,
                  ),
                )
              else
                const SizedBox(width: 24),
              Expanded(
                child: Draggable<String>(
                  data: full,
                  feedback: Material(child: Text(name)),
                  child: Tooltip(
                    message: join(home, full),
                    child: InkWell(
                      onTap: busy || (!dir && !writable)
                          ? null
                          : () => run(() => act(dir ? 'enter' : 'preview')),
                      child: Row(
                        children: [
                          entryIcon(name, row['kind'], open: open),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              name,
                              style: const TextStyle(fontSize: 13, color: ink),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 28,
                height: 34,
                child: PopupMenuButton<String>(
                  tooltip: _ui(context, '更多操作'),
                  padding: EdgeInsets.zero,
                  icon: const Icon(Icons.more_horiz, size: 17, color: muted),
                  enabled: !busy,
                  onSelected: (v) => run(() => act(v)),
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'insert',
                      child: _UiLabel('插入路径'),
                    ),
                    if (writable && !dir && (row['bytes'] ?? 0) <= chunk)
                      const PopupMenuItem(
                        value: 'edit',
                        child: _UiLabel('编辑文本'),
                      ),
                    if (writable)
                      const PopupMenuItem(
                        value: 'download',
                        child: _UiLabel('下载'),
                      ),
                    if (writable)
                      const PopupMenuItem(
                        value: 'delete',
                        child: _UiLabel('删除'),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        folder: dir,
      ),
      if (dir && open) ...playgroundEntries(full, depth + 1),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final writable = relative != null;
    final picked = rows.where((e) => selected.contains(e['name'])).toList();
    final eligible = rows
        .where((e) => ['file', 'dir'].contains(e['kind']))
        .toList();
    final crumbs = path.isEmpty ? <String>[] : path.split('/');
    final sorted = widget.insertPath == null ? sortedRows : rows;
    Widget table(double width, {bool treeVisible = false}) => Column(
      children: [
        if (widget.insertPath != null)
          Container(
            margin: const EdgeInsets.only(top: 2, bottom: 4),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xffdfe6ef)),
            ),
            child: PopupMenuButton<int>(
              tooltip: join(home, path),
              enabled: !busy,
              onSelected: (i) => run(() => navigate(crumbs.take(i).join('/'))),
              itemBuilder: (_) => [
                for (var i = 0; i <= crumbs.length; i++)
                  CheckedPopupMenuItem(
                    value: i,
                    checked: i == crumbs.length,
                    child: Text(
                      i == 0 ? home : join(home, crumbs.take(i).join('/')),
                    ),
                  ),
              ],
              child: SizedBox(
                height: 32,
                child: Row(
                  children: [
                    const Icon(
                      Icons.folder_open_outlined,
                      size: 16,
                      color: muted,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        crumbs.isEmpty
                            ? home
                            : crumbs.length == 1
                            ? join(home, crumbs.last)
                            : '… / ${crumbs.last}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const Icon(Icons.unfold_more, size: 14, color: muted),
                  ],
                ),
              ),
            ),
          ),
        if (widget.insertPath == null) ...[fileToolbar(picked, treeVisible)],
        if (widget.insertPath != null)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              treeAction('刷新', Icons.refresh, () => navigate(path)),
              treeAction(
                '上传文件',
                Icons.upload_file_outlined,
                writable ? () => pickUpload(false) : null,
              ),
              treeAction(
                '新建目录',
                Icons.create_new_folder_outlined,
                writable ? () => create(true) : null,
              ),
              treeAction(
                hidden ? '隐藏点文件' : '显示隐藏项',
                hidden ? Icons.visibility : Icons.visibility_off_outlined,
                () async {
                  hidden = !hidden;
                  tree.clear();
                  await navigate(path);
                },
                selected: hidden,
              ),
            ],
          ),
        if (transfers.isNotEmpty) _transfersStrip(),
        if (busy) ...[
          LinearProgressIndicator(value: progress ?? 0),
          Row(
            children: [
              Expanded(
                child: Text(
                  activity,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                onPressed: () => setState(() => cancelled = true),
                child: const _UiLabel('取消'),
              ),
            ],
          ),
        ],
        const Divider(height: 1),
        if (widget.insertPath == null && !iconView) listHeader(eligible, width),
        Expanded(
          child: blankDropTarget(
            blankSurface(
              rows.isEmpty
                  ? Center(child: Text(busy ? '读取中…' : '此目录为空'))
                  : widget.insertPath != null
                  ? ListView(children: playgroundEntries(path, 0))
                  : marqueeArea(
                      iconView
                          ? iconGrid(sorted)
                          : ListView.builder(
                              itemCount: sorted.length,
                              itemBuilder: (context, i) {
                                final row = sorted[i],
                                    name = row['name'] as String,
                                    dir = row['kind'] == 'dir',
                                    file = row['kind'] == 'file';
                                final editable =
                                    file &&
                                    writable &&
                                    (row['bytes'] ?? 0) <= chunk;
                                final modified = row['modified'] is num
                                    ? DateTime.fromMillisecondsSinceEpoch(
                                        row['modified'] * 1000,
                                      ).toLocal().toString().split('.').first
                                    : '—';
                                return KeyedSubtree(
                                  key: _rowKey(name),
                                  child: dropRow(
                                    dir ? join(path, name) : path,
                                    Listener(
                                      onPointerDown: (_) => pressedWasSelected =
                                          selected.length == 1 &&
                                          selected.contains(name),
                                      child: ListTile(
                                        selected: selected.contains(name),
                                        selectedTileColor: paleBlue,
                                        // 复选框槽宽固定为 40，标题栏用同样的 40 + 8 缩进对齐。
                                        leading: SizedBox(
                                          width: 40,
                                          height: 40,
                                          child: Checkbox(
                                            materialTapTargetSize:
                                                MaterialTapTargetSize
                                                    .shrinkWrap,
                                            value: selected.contains(name),
                                            onChanged:
                                                busy ||
                                                    !writable ||
                                                    (!dir && !file)
                                                ? null
                                                : (_) => selectEntry(
                                                    name,
                                                    toggle: true,
                                                  ),
                                          ),
                                        ),
                                        horizontalTitleGap: 8,
                                        minLeadingWidth: 0,
                                        title: GestureDetector(
                                          // 双击打开（目录进入、表格进表格编辑器、压缩包解压）。
                                          onDoubleTap: writable && !busy
                                              ? () => run(
                                                  () => openEntry(row, name),
                                                )
                                              : null,
                                          child: Row(
                                            children: [
                                              entryIcon(name, row['kind']),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: fileName(
                                                  name,
                                                  style: const TextStyle(
                                                    color: brandBlue,
                                                    fontSize: 13,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                              horizontal: 16,
                                            ),
                                        onTap: busy
                                            ? null
                                            : () {
                                                if (!writable) return;
                                                // 按下前就已经选中 → 这是第二击，进入重命名。
                                                if (pressedWasSelected) {
                                                  pressedWasSelected = false;
                                                  startRename(name);
                                                  return;
                                                }
                                                selectEntry(name);
                                              },
                                        trailing: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(
                                              width: width * .065,
                                              child: Text(
                                                dir
                                                    ? '目录'
                                                    : file
                                                    ? '文件'
                                                    : '其他',
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                ),
                                              ),
                                            ),
                                            SizedBox(
                                              width: width * .11,
                                              child: Text(
                                                dir
                                                    ? '文件夹'
                                                    : _formatSize(row['bytes']),
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: muted,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                            SizedBox(
                                              width: width * .115,
                                              child: Text(
                                                '${row['permissions'] ?? '—'}',
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: muted,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                            SizedBox(
                                              width: max(140, width * .21),
                                              child: Text(
                                                modified,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: muted,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                            SizedBox(
                                              width: 36,
                                              height: 34,
                                              child: MacMenuButton<String>(
                                                enabled:
                                                    writable &&
                                                    !busy &&
                                                    (file || dir),
                                                tooltip: _ui(context, '更多操作'),
                                                entries: () => rowMenuItems(
                                                  file: file,
                                                  dir: dir,
                                                  editable: editable,
                                                  name: name,
                                                  icon: true,
                                                ),
                                                onSelected: (v) => run(
                                                  () => rowAction(v, row, name),
                                                ),
                                                child: const Icon(
                                                  Icons.more_horiz,
                                                  size: 17,
                                                  color: muted,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 5),
                                            tool(
                                              '下载',
                                              Icons.download_outlined,
                                              writable && (dir || file)
                                                  ? () => download([row])
                                                  : null,
                                            ),
                                            const SizedBox(width: 5),
                                            tool(
                                              '删除',
                                              Icons.delete_outline,
                                              writable && (dir || file)
                                                  ? () =>
                                                        run(() => remove([row]))
                                                  : null,
                                              danger: true,
                                            ),
                                            SizedBox(
                                              width: max(0, width * .17 - 116),
                                            ),
                                          ],
                                        ),
                                        shape: const Border(
                                          bottom: BorderSide(
                                            color: Color(0xffe4eaf3),
                                          ),
                                        ),
                                      ),
                                    ),
                                    folder: dir,
                                    entry: row,
                                    sourceDir: path,
                                  ),
                                );
                              },
                            ),
                    ),
            ),
          ),
        ),
      ],
    );
    if (widget.insertPath != null) {
      return dropSurface(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: table(740),
        ),
      );
    }
    return LayoutBuilder(
      builder: (_, bounds) {
        final treeVisible = showTree ?? bounds.maxWidth >= 960;
        Widget panel(Widget child, {bool sidebar = false}) => Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: sidebar
              ? (Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xff29292b)
                    : const Color(0xfff4f4f6))
              : Theme.of(context).colorScheme.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: Theme.of(context).colorScheme.onSurface
                  .withValues(alpha: .09),
            ),
          ),
          child: child,
        );
        return dropSurface(
          Row(
            children: [
              if (treeVisible) ...[
                SizedBox(
                  width: (bounds.maxWidth * .20).clamp(166.0, 376.0),
                  child: panel(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          height: 52,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            child: Row(
                              children: [
                                const Expanded(
                                  child: _UiLabel(
                                    '目录',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                treeAction(
                                  '刷新目录树',
                                  Icons.refresh,
                                  refreshDirectoryTree,
                                ),
                              ],
                            ),
                          ),
                        ),
                        const Divider(height: 1),
                        Expanded(
                          child: ListView(
                            padding: const EdgeInsets.all(8),
                            children: branch('', home, 0),
                          ),
                        ),
                      ],
                    ),
                    sidebar: true,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: panel(
                  Focus(
                    focusNode: _pasteFocus,
                    autofocus: true,
                    onKeyEvent: handleListKey,
                    child: Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerDown: (_) {
                        final focused =
                            FocusManager.instance.primaryFocus?.context;
                        if (focused
                                    ?.findAncestorWidgetOfExactType<
                                      EditableText
                                    >() ==
                                null &&
                            !_pasteFocus.hasFocus) {
                          _pasteFocus.requestFocus();
                        }
                      },
                      child: LayoutBuilder(
                        builder: (_, c) => c.maxWidth >= 740
                            ? table(c.maxWidth, treeVisible: treeVisible)
                            : SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: SizedBox(
                                  width: 740,
                                  height: c.maxHeight,
                                  child: table(740, treeVisible: treeVisible),
                                ),
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 文件预览窗口，可在默认大小与占满应用窗口的最大化状态之间切换。
Future<void> _withDroppedFiles(
  DropDoneDetails event,
  Future<void> Function(Iterable<String>) action,
) async {
  final access = <Uint8List>[];
  try {
    for (final item in event.files) {
      final bookmark = item.extraAppleBookmark;
      if (Platform.isMacOS &&
          bookmark != null &&
          await DesktopDrop.instance.startAccessingSecurityScopedResource(
            bookmark: bookmark,
          )) {
        access.add(bookmark);
      }
    }
    await action(event.files.map((f) => f.path));
  } finally {
    for (final bookmark in access) {
      await DesktopDrop.instance.stopAccessingSecurityScopedResource(
        bookmark: bookmark,
      );
    }
  }
}
