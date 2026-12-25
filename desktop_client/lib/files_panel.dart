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
  _FileTransfer.forDownload(this.api, String path, {bool stream = false})
    : file = {
        'direction': 'download',
        'path': path,
        if (stream) 'stream': true,
      };
  static const chunk = 4 * 1024 * 1024;
  final ServerApi api;
  final Map<String, Object?> file;
  Future<String>? _token;

  Future<String> _authorize() async =>
      (await api.call({'op': 'transfer', 'file': file}))['token'] as String;

  // Return the headers immediately. Media reads consume the response as it
  // arrives, while regular transfers still collect and check a complete chunk.
  Future<HttpClientResponse> _request(
    int offset, {
    Uint8List? body,
    bool probe = false,
    ({int height, int index})? video,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final auth = _token ??= _authorize();
      final String token;
      try {
        token = await auth;
      } catch (_) {
        if (identical(_token, auth)) _token = null;
        rethrow;
      }
      final req = await _ImageRequest.post(
        api._http,
        api._endpoint('/v1/data'),
      );
      req.followRedirects = false;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set('X-Offset', offset.toString());
      if (probe) req.headers.set('X-Probe', '1');
      if (video != null) {
        req.headers.set('X-Video-Height', video.height);
        req.headers.set('X-Video-Segment', video.index);
      }
      req.headers.contentType = ContentType.binary;
      req.contentLength = body?.length ?? 0;
      if (body != null) req.add(body);
      final res = await req.close();
      if (res.statusCode == 200) return res;
      if (res.statusCode == 401 && attempt == 0) {
        await _ImageRequest.body(res).drain<void>();
        if (identical(_token, auth)) _token = null;
        continue;
      }
      final bytes = await _collect(res);
      final reason = utf8.decode(
        bytes.take(512).toList(),
        allowMalformed: true,
      );
      if (file['stream'] == true &&
          offset == 0 &&
          res.statusCode == HttpStatus.conflict &&
          reason.trim() == '偏移或大小超限') {
        throw const HttpException('当前服务端不支持播放超过 10 GiB 的媒体，请升级服务端后重试。');
      }
      throw HttpException('文件传输 HTTP ${res.statusCode}：$reason');
    }
    throw StateError('文件传输授权失败');
  }

  Future<Uint8List> _collect(
    HttpClientResponse res, {
    int limit = chunk,
  }) async {
    final buffer = BytesBuilder(copy: false);
    await for (final bytes in _ImageRequest.body(res)) {
      buffer.add(bytes);
      if (buffer.length > limit) {
        throw const FormatException('文件分块超限');
      }
    }
    return buffer.takeBytes();
  }

  Future<int> upload(int offset, {Uint8List? body}) async {
    if (api is _SshWorkspace) {
      final result = await api.call({
        ...file,
        'op': 'chunk',
        'offset': offset,
        if (body != null) 'data': base64Encode(body),
      });
      return result['offset'] as int;
    }
    final res = await _request(offset, body: body, probe: body == null);
    return jsonDecode(utf8.decode(await _collect(res)))['offset'] as int;
  }

  ({int total, String version}) _metadata(HttpHeaders headers, int offset) {
    final total = int.tryParse(headers.value('x-total') ?? '');
    final version = headers.value('x-version');
    if (total == null || total < offset || version == null) {
      throw const FormatException('下载响应缺少有效的长度或版本');
    }
    return (total: total, version: version);
  }

  Future<({Uint8List bytes, int total, String version})> download(
    int offset, {
    bool probe = false,
  }) async {
    if (api is _SshWorkspace) {
      final result = await api.call({
        ...file,
        'op': 'chunk',
        'offset': offset,
        'probe': probe,
      });
      return (
        bytes: base64Decode(result['data']),
        total: result['total'] as int,
        version: result['version'] as String,
      );
    }
    final res = await _request(offset, probe: probe);
    final bytes = await _collect(res);
    final meta = _metadata(res.headers, offset);
    return (bytes: bytes, total: meta.total, version: meta.version);
  }

  /// 探测和分块下载共用一个令牌，图片窗口也能在文件管理关闭后独立读取。
  Future<Uint8List?> readWhole(
    int limit, {
    VoidCallback? check,
    ValueChanged<double>? onProgress,
  }) async {
    final probe = await download(0, probe: true);
    check?.call();
    if (probe.total > limit) return null;
    final bytes = BytesBuilder(copy: false);
    while (bytes.length < probe.total) {
      final reply = await download(bytes.length);
      check?.call();
      if (reply.version != probe.version || reply.total != probe.total) {
        throw StateError('文件已更改，请重新下载');
      }
      if (reply.bytes.length != min(chunk, probe.total - bytes.length)) {
        throw StateError('下载分块不完整');
      }
      bytes.add(reply.bytes);
      onProgress?.call(bytes.length / probe.total);
    }
    return bytes.takeBytes();
  }

  Future<Uint8List> readGalleryImage() async {
    final bytes = await readWhole(galleryImageLimit);
    if (bytes == null) throw StateError(_imageTooLarge);
    return bytes;
  }
}

Future<MediaStreamServer> openRemoteMedia(
  ServerApi api,
  String path,
  String ext, {
  bool homePreview = false,
}) async {
  final transfer = homePreview
      ? _FileTransfer(api, {'direction': 'homestream', 'path': path})
      : _FileTransfer.forDownload(api, path, stream: true);
  if (api is _SshWorkspace) {
    if (ext == 'mkv') throw const HttpException('MKV 转码需要通过星巡服务连接');
    final meta = await transfer.download(0, probe: true);
    Stream<List<int>> read(int offset) async* {
      final part = await transfer.download(offset);
      if (part.version != meta.version || part.total != meta.total) {
        throw const FormatException('播放期间文件已更改');
      }
      yield part.bytes;
    }

    return MediaStreamServer.open(ext, meta.total, _FileTransfer.chunk, read);
  }
  // Direct playback reuses the first block. Matroska only needs the metadata
  // of the source file. AVPlayer will request the transcoded segments instead.
  final needsHls = ext == 'mkv';
  final first = await transfer._request(0, probe: needsHls);
  if (needsHls) await first.drain<void>();
  try {
    final meta = transfer._metadata(first.headers, 0);
    final canTranscode =
        first.headers.value('x-video-hls') == '1' &&
        mediaTypes[ext]!.startsWith('video/');
    HlsSource? hlsSource;
    if (needsHls) {
      int number(String key) =>
          int.tryParse(first.headers.value(key) ?? '') ?? 0;
      final duration = number('x-video-duration-ms');
      final side = min(number('x-video-width'), number('x-video-height'));
      if (!canTranscode || duration <= 0 || duration > 604800000 || side <= 0) {
        throw const HttpException(
          '无法读取 MKV 播放信息，请检查文件，或升级服务端并确认已安装 FFmpeg 和 ffprobe。',
        );
      }
      hlsSource = (durationMs: duration, shortSide: side);
    }

    Future<HttpClientResponse> checkedResponse(
      int offset, {
      ({int height, int index})? video,
    }) async {
      final res = await transfer._request(offset, video: video);
      try {
        if (transfer._metadata(res.headers, offset) != meta) {
          throw const FormatException('播放期间文件已更改');
        }
        if (video != null &&
            res.headers.contentType?.mimeType != 'video/mp2t') {
          throw const FormatException('服务器未返回视频分段');
        }
      } catch (_) {
        await res.listen(null).cancel();
        rethrow;
      }
      return res;
    }

    Stream<List<int>> read(int offset) async* {
      yield* await checkedResponse(offset);
    }

    Future<Uint8List> segment(int height, int index) async {
      final res = await checkedResponse(
        0,
        video: (height: height, index: index),
      );
      return transfer._collect(res, limit: 12 * 1024 * 1024);
    }

    return await MediaStreamServer.open(
      ext,
      meta.total,
      _FileTransfer.chunk,
      read,
      initial: needsHls ? null : first,
      segment: canTranscode ? segment : null,
      hlsSource: hlsSource,
    );
  } catch (_) {
    if (!needsHls) await first.listen(null).cancel();
    rethrow;
  }
}

/// 浏览和缓存使用主目录下的路径，移动请求使用工作区内的相对路径。
class _DraggedEntry {
  const _DraggedEntry({
    required this.api,
    required this.workspace,
    required this.directory,
    required this.name,
    required this.kind,
    required this.relativePath,
  });
  final ServerApi api;
  final String workspace;
  final String directory;
  final String name;
  final String kind;
  final String relativePath;
}

bool _validFileName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains(RegExp(r'[/\\\x00]')) &&
    !(Platform.isWindows && name.contains(':'));

/// 默认读取工作目录。文件管理的主目录视图还会使用 home 返回的位置标记。
Future<List<Map<String, dynamic>>> _directoryEntries(
  ServerApi api,
  String dir, {
  required VoidCallback check,
  required bool hideHidden,
  ValueChanged<Map<String, dynamic>>? onHome,
}) async {
  final result = <Map<String, dynamic>>[];
  await for (final page in _directoryPages(
    api,
    dir,
    check: check,
    hideHidden: hideHidden,
    onHome: onHome,
  )) {
    result.addAll(page.entries);
  }
  return result;
}

/// 图库逐页展示，文件管理器的批量操作仍读取完整列表。
typedef _DirectoryPage = ({
  List<Map<String, dynamic>> entries,
  List<String> folders,
  String? next,
});

Stream<_DirectoryPage> _directoryPages(
  ServerApi api,
  String dir, {
  required VoidCallback check,
  required bool hideHidden,
  ValueChanged<Map<String, dynamic>>? onHome,
  bool previewFolders = false,
  String? after,
}) async* {
  final cursors = <String>{?after};
  String? next = after;
  do {
    check();
    final page = await api.call({
      'op': onHome == null ? 'page' : 'home',
      'path': dir.isEmpty ? '.' : dir,
      'after': next,
      'hide_hidden': hideHidden,
      if (previewFolders && next == null) 'folder_preview': true,
    });
    check();
    onHome?.call(page);
    next = page['next'];
    if (next != null && !cursors.add(next)) {
      throw const FormatException('目录分页游标重复');
    }
    final preview = page['folder_preview'];
    yield (
      entries: (page['entries'] as List).cast<Map<String, dynamic>>(),
      folders: preview is List
          ? preview.whereType<String>().toList()
          : const <String>[],
      next: next,
    );
  } while (next != null);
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

class _FilesPanelState extends State<_FilesPanel>
    with _FinderPresentation<_FilesPanel> {
  static const chunk = _FileTransfer.chunk;

  /// 客户端在线编辑的文本上限，与服务端写入上限保持一致。
  static const textEditLimit = 4 * 1024 * 1024;
  String path = '', home = '主目录', activity = '';
  String? workspace;
  bool homePreview = false;
  bool canPreviewHome(String dir, String name) =>
      homePreview &&
      widget.insertPath == null &&
      !name.startsWith('.') &&
      !dir.split('/').any((part) => part.startsWith('.'));
  bool hidden = false, cancelled = false;
  @override
  bool busy = false;
  double? progress;

  /// 正在跑和刚跑完的后台传输任务。
  final List<FileTransferTask> transfers = [];

  /// 当前 zone 里正在执行的传输任务（没有就是普通操作）。
  FileTransferTask? get task => _zoneTask;
  final tree = <String, List<Map<String, dynamic>>>{};
  final expanded = <String>{''};
  @override
  final selected = <String>{};
  String? selectionAnchor;
  bool iconView = false;
  _FileInput? activeInput;
  final queryFocus = FocusNode(debugLabel: 'file-search');

  void updateFiles(VoidCallback action) => setState(action);

  List<Map<String, dynamic>> get rows => tree[path] ?? [];
  String join(String parent, String child) =>
      parent.isEmpty ? child : '$parent/$child';
  // Uri.directory() 保留尾部分隔符，上传文件夹时仍需使用最后一级目录名。
  String basename(String local) =>
      File(local).uri.pathSegments
          .lastWhere((segment) => segment.isNotEmpty, orElse: () => '');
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
    if (widget.insertPath == null) {
      openDirectory('');
      return;
    }
    run(() async {
      await navigate('');
      if (workspace != null && workspace!.isNotEmpty) {
        await navigate(workspace!);
      }
    });
  }

  @override
  void dispose() {
    _navigation?.request.cancel();
    _livePanels.remove(this);
    FocusManager.instance.removeEarlyKeyEventHandler(pathCompletionKey);
    _pasteFocus.dispose();
    renameController.dispose();
    renameFocus.dispose();
    location.dispose();
    locationFocus.dispose();
    searchBase.dispose();
    query.dispose();
    queryFocus.dispose();
    super.dispose();
  }

  String? pendingDirectory;
  ({String path, _ImageRequest request})? _navigation;
  @override
  bool get canNavigate => !busy || _navigation != null;
  String get navigationPath => _navigation?.path ?? path;

  /// 当前目录是否可写：位于工作目录内时可编辑、拖放与右键操作。
  @override
  bool get writable => relative != null;
  final _pasteFocus = FocusNode(debugLabel: 'files-paste');

  final _history = [''];
  int _historyIndex = 0;

  void openDirectory(String directory) {
    if (busy) {
      pendingDirectory = directory;
      _navigation?.request.cancel();
      return;
    }
    run(() => _browse(directory));
  }

  // 只有单纯的目录导航可中断。写入、搜索等操作中的 navigate 仍由 run 串行保护。
  Future<void> _browse(String dir, {int? historyIndex}) async {
    final request = _ImageRequest(timeoutMessage: '目录读取超时');
    _navigation = (path: dir, request: request);
    try {
      await request.run(
        () => navigate(dir, request: request, historyIndex: historyIndex),
      );
    } catch (_) {
      if (pendingDirectory == null && !cancelled) rethrow;
    } finally {
      _navigation = null;
    }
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

  /// 后台传输不锁住界面；只有写入远程文件的操作才通知对应目录刷新。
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
    } catch (error) {
      created.finished = true;
      final message = error.toString().replaceFirst('Bad state: ', '');
      created.error = message;
      if (mounted) widget.notify(message);
    } finally {
      if (mounted) {
        setState(() {});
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
  }) => _directoryEntries(
    widget.api,
    dir,
    check: check,
    hideHidden: browse && !hidden,
    onHome: browse
        ? (page) {
            workspace = page['workspace'];
            home = page['home_label'] ?? '主目录';
          }
        : null,
  );

  void retainVisibleSelection() {
    if (selected.isEmpty && selectionAnchor == null) return;
    final names = rows.map((row) => row['name'] as String).toSet();
    selected.retainAll(names);
    if (!names.contains(selectionAnchor)) selectionAnchor = null;
  }

  Future<void> navigate(
    String dir, {
    _ImageRequest? request,
    int? historyIndex,
  }) async {
    final api = widget.api;
    void checkCurrent() {
      check();
      if (!identical(api, widget.api) ||
          request != null &&
              (_navigation?.request != request || pendingDirectory != null)) {
        throw StateError('操作已取消');
      }
    }

    // 列表和工作区标记一起提交，避免过期分页改变当前目录的写入范围。
    String? root;
    var previewEnabled = false;
    late String label;
    Future<List<Map<String, dynamic>>> read(String directory) =>
        _directoryEntries(
          api,
          directory,
          check: checkCurrent,
          hideHidden: !hidden,
          onHome: (page) {
            root = page['workspace'];
            previewEnabled = page['home_preview'] == true;
            label = page['home_label'] ?? '主目录';
          },
        );

    final list = await read(dir);
    final ancestors = <String, List<Map<String, dynamic>>>{};
    var parent = '';
    for (final segment in dir.split('/').where((s) => s.isNotEmpty)) {
      if (widget.insertPath == null && !tree.containsKey(parent)) {
        ancestors[parent] = await read(parent);
      }
      parent = join(parent, segment);
    }
    checkCurrent();
    setState(() {
      workspace = root;
      homePreview = previewEnabled;
      home = label;
      tree.addAll(ancestors);
      tree[dir] = list;
      if (dir == path) {
        retainVisibleSelection();
      } else {
        selected.clear();
        selectionAnchor = null;
        // 只记录成功切换的目录，取消、失败与原地刷新都保留前进历史。
        if (historyIndex != null) {
          _historyIndex = historyIndex;
        } else if (widget.insertPath == null) {
          _history.removeRange(_historyIndex + 1, _history.length);
          _history.add(dir);
          _historyIndex++;
        }
      }
      path = dir;
      activeInput = null;
      location.text = '/$dir';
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
    if (!_validFileName(name)) throw StateError('文件名称无效');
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
        const MacMenuEntry<String>.item(
          '上传文件',
          value: 'upload',
          icon: Icons.upload_file_outlined,
        ),
        const MacMenuEntry<String>.item(
          '上传文件夹',
          value: 'upload-folder',
          icon: Icons.drive_folder_upload_outlined,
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
    if (action == 'upload' || action == 'upload-folder') {
      await run(() => pickUpload(action == 'upload-folder'));
    } else if (action == 'paste') {
      await pasteFromClipboard();
    } else if (action == 'dragOut') {
      await chooseDragOutDir();
    } else {
      await run(() => create(action == 'folder'));
    }
  }

  // 空白处的单击与框选均由 startMarquee 在按下时判定。等待双击超时
  // 后再做命中测试，可能已切换视图，把原先的文件位置当成空白处。
  Widget blankSurface(Widget child) => GestureDetector(
    key: const ValueKey('file-blank-surface'),
    behavior: HitTestBehavior.opaque,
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
    await announceDirectoriesChanged({path});
  }

  Future<void> edit(String name, bool append) async {
    final target = join(relative!, name);
    final data = base64Decode(
      (await widget.api.call({'op': 'read', 'path': target}))['data'],
    );
    check();
    // 追加模式从空内容开始；编辑模式必须先确认是可解码的文本。
    final text = append ? '' : _decodeFileText(data);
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

  /// 后缀属于已知二进制类型时不做文本编辑。
  bool binaryName(String name) =>
      binaryFileExtensions.contains(extensionOf(name));

  /// 可解码为 UTF-8 且不含 NUL 字节时返回文本，否则按二进制处理。
  /// 读取整个文件；超过上限时返回 null。
  Future<Uint8List?> readWhole(String target, int limit) =>
      _FileTransfer.forDownload(widget.api, target).readWhole(
        limit,
        check: check,
        onProgress: (value) => status('读取 $target', value),
      );

  /// 读取小文本文件；超过编辑器上限时返回 null，交回原有预览流程。
  Future<Uint8List?> readText(String target) =>
      readWhole(target, textEditLimit);

  /// Capture the path and contents now, before the file list navigates away.
  void showFileWindow(String label, Widget preview) {
    if (!mounted) return;
    setState(() {
      busy = false;
      activity = label;
    });
    _openFloatingEditor(context, (_, _) => preview, title: label);
  }

  /// 打开代码编辑窗口；保存时带上原始摘要，服务端会拒绝覆盖已变更的文件。
  Future<void> showEditor({
    required String name,
    required String target,
    required Uint8List original,
    required String initialText,
    bool append = false,
  }) async {
    final api = widget.api;
    final fullPath = join(home, target);
    List<int> savedBytes = original;
    _openFloatingEditor(
      context,
      (_, _) => FileCodeEditorWindow(
        name: name,
        path: fullPath,
        initialText: initialText,
        append: append,
        onSave: (text, appended) async {
          await api.call({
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
    await announceDirectoriesChanged({path});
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
        _refreshes.remove(directory);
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
    await announceDirectoriesChanged({directory});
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
    final root = workspace;
    if (root != null) {
      final directory = parts.fold(root, join);
      await announceDirectoriesChanged({directory}, includeSelf: true);
    }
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
    final handle = await File(local).open();
    try {
      final total = await handle.length();
      // 续传 ID 仍按每块 SHA-256 的十六进制文本依次计算，避免保留所有块的摘要。
      Stream<List<int>> blockHashes() async* {
        final timer = Stopwatch()..start();
        transferStatus('校验 $name', 0, total, 0, timer);
        for (var n = 0; n < total; n += chunk) {
          check();
          final length = min(chunk, total - n);
          final bytes = await handle.read(length);
          if (bytes.length != length) throw StateError('源文件已更改');
          yield sha256.convert(bytes).toString().codeUnits;
          transferStatus('校验 $name', n + length, total, 0, timer);
        }
      }

      final id = await sha256.bind(blockHashes()).single;
      final op = {
        'direction': 'upload',
        'path': target,
        'total': total,
        'id': id.toString(),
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
      await _browse(join(path, name));
      return;
    }
    if (!writable) {
      if (row['kind'] == 'file') await previewHome(name);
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
    final extend = modifyingSelection;
    setState(() {
      marqueeActive = true;
      marqueeFrom = event.position;
      marqueeTo = event.position;
      marqueeLocalFrom = event.localPosition;
      marqueeLocalTo = event.localPosition;
      marqueeBase = extend ? Set<String>.from(selected) : <String>{};
      if (!extend) {
        selected.clear();
        selectionAnchor = null;
      }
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
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || renaming != name) return;
      renameFocus.requestFocus();
      // 通过挂载后的编辑器选中主文件名，让 macOS 首次右键也能显示文本菜单。
      final dot = name.lastIndexOf('.');
      final selection = TextSelection(
        baseOffset: 0,
        extentOffset: dot > 0 ? dot : name.length,
      );
      renameFocus.context
          ?.findAncestorStateOfType<EditableTextState>()
          ?.userUpdateTextEditingValue(
            renameController.value.copyWith(selection: selection),
            SelectionChangedCause.keyboard,
          );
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
      await announceDirectoriesChanged({path});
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
          selectAllOnFocus: false,
          style: const TextStyle(fontSize: 13),
          decoration: InputDecoration(
            isDense: true,
            filled: true,
            fillColor: Theme.of(context).colorScheme.surface,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 5,
              vertical: 4,
            ),
            border: const OutlineInputBorder(),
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
      onWillAcceptWithDetails: (details) {
        if (moveTarget(details.data, path) == null) return false;
        setState(() => dragOverBlank = true);
        return true;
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
                  color: brandBlue.withValues(alpha: .08),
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
            ? brandBlue.withValues(alpha: .16)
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
      onWillAcceptWithDetails: (details) {
        if (busy || !writable || moveTarget(details.data, directory) == null) {
          return false;
        }
        setState(() => dragOverDirectory = directory);
        return true;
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

  /// 只在同一连接和工作区内移动，拒绝同目录、自身或自身子目录。
  String? moveTarget(_DraggedEntry entry, String directory) {
    if (!identical(entry.api, widget.api) ||
        entry.workspace != workspace ||
        entry.directory == directory) {
      return null;
    }
    final target = relativeToWorkspace(directory);
    if (target == null ||
        !entry.relativePath.split('/').every(_validFileName) ||
        (target.isNotEmpty && !target.split('/').every(_validFileName))) {
      return null;
    }
    if (entry.kind == 'dir' &&
        (target == entry.relativePath ||
            target.startsWith('${entry.relativePath}/'))) {
      return null;
    }
    return target.isEmpty ? '.' : target;
  }

  /// 把条目移动到目标目录（服务端 `op: move`，保持文件名不变）。
  Future<void> move(_DraggedEntry entry, String directory) async {
    final target = moveTarget(entry, directory);
    if (target == null) return;
    await widget.api.call({
      'op': 'move',
      'path': entry.relativePath,
      'target': target,
    });
    if (!mounted || !identical(entry.api, widget.api)) return;
    widget.notify('已移动 ${entry.name}');
    tree.remove(entry.directory);
    tree.remove(directory);
    await navigate(directory);
    // 源目录通常属于另一个窗口，必须让它们一起刷新，否则那一行会一直留着。
    await announceDirectoriesChanged({entry.directory, directory});
  }

  /// 通知同一连接的文件管理窗口。前台操作已更新自身，后台上传则需一并刷新。
  Future<void> announceDirectoriesChanged(
    Set<String> directories, {
    bool includeSelf = false,
  }) async {
    if (!mounted) return;
    await Future.wait([
      for (final panel in _livePanels)
        if (panel.mounted &&
            (includeSelf || panel != this) &&
            identical(panel.widget.api, widget.api))
          // 拖入折叠目录时，发起窗口可能还没有该目录的缓存。
          panel.refreshChangedDirectories(
            panel == this
                ? directories
                : directories.where(panel.tree.containsKey).toSet(),
          ),
    ]);
  }

  /// 正在处理其它操作时，跨窗口刷新推迟到本轮操作结束后再做。
  final _pendingDirectories = <String>{};
  final _refreshes = <String, Object>{};

  /// 后台只更新目标目录缓存，不改变当前路径、输入框或展开状态。
  Future<void> refreshChangedDirectories(Set<String> directories) async {
    if (!mounted) return;
    if (busy) {
      _pendingDirectories.addAll(directories);
      return;
    }
    await Future.wait(directories.map(_refreshDirectory));
  }

  Future<void> _refreshDirectory(String dir) async {
    final previous = tree[dir];
    final api = widget.api;
    final request = _refreshes[dir] = Object();
    void checkCurrent() {
      // 同一目录的新请求或前台导航已更新缓存时，丢弃旧响应并停止翻页。
      if (!mounted ||
          !identical(widget.api, api) ||
          _refreshes[dir] != request ||
          !identical(tree[dir], previous)) {
        throw StateError('目录刷新已过期');
      }
    }

    try {
      final list = await _directoryEntries(
        api,
        dir,
        check: checkCurrent,
        hideHidden: !hidden,
        onHome: (page) {
          if (page['workspace'] != workspace ||
              (page['home_label'] ?? '主目录') != home) {
            throw StateError('工作目录已改变');
          }
        },
      );
      checkCurrent();
      if (busy) {
        _pendingDirectories.add(dir);
        return;
      }
      setState(() {
        tree[dir] = list;
        if (dir == path) retainVisibleSelection();
      });
    } catch (_) {
      // 后台读取失败或已过期时保留旧列表，不打断用户当前操作。
    } finally {
      if (_refreshes[dir] == request) _refreshes.remove(dir);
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
    final parent = relativeToWorkspace(dir);
    if (!writable ||
        parent == null ||
        !_validFileName(name) ||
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
        api: widget.api,
        workspace: workspace!,
        directory: dir,
        name: name,
        kind: kind,
        relativePath: join(parent, name),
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
    required String parent,
    required bool file,
    required bool dir,
    required bool editable,
    required String name,
    bool icon = false,
  }) {
    final copyPath = copyPathEntry(
      absolute(join(parent, name)),
      directory: dir,
      icon: icon,
    );
    if (relativeToWorkspace(parent) == null) return [copyPath];
    return [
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
      copyPath,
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
  }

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
      case 'delete':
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
    // 右键按住时行的手势可能先于文本框响应，避免文件菜单盖住选区菜单。
    if (parent == path && renaming == name) return;
    if (busy) return;
    final picked = await showMacMenu<String>(
      context: context,
      position: globalPosition,
      entries: rowMenuItems(
        parent: parent,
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
    } finally {
      // 即使批量上传中途取消，也可能已有项目成功写入。
      await announceDirectoriesChanged({directory}, includeSelf: true);
    }
  }

  /// 打开本地文件浏览面板：和远程当前目录互相拷贝。
  Future<void> openLocalBrowser() async {
    if (!mounted) return;
    final remote = rows.where((r) => selected.contains(r['name'])).toList();
    final directory = path;
    final base = relative;
    final remoteDirectory = join(home, directory);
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
    _openFloatingEditor(
      context,
      (_, _) => LocalBrowserPanel(
        initialDirectory: start!,
        remoteDirectory: remoteDirectory,
        remoteCount: remote.length,
        onDirectoryChanged: (dir) {
          _localDir = dir;
          unawaited(_saveLocalDir(dir));
        },
        onUpload: (paths) async {
          if (!mounted) throw StateError('原文件管理窗口已关闭，请重新打开本地文件窗口');
          await uploadPaths(paths, destination: directory);
        },
        onDownloadHere: (dir) async {
          if (!mounted) throw StateError('原文件管理窗口已关闭，请重新打开本地文件窗口');
          if (base == null) throw StateError('当前目录不在可写工作区内，无法下载');
          if (remote.isEmpty) return;
          await startTransfer(
            '下载',
            remote.length == 1
                ? remote.first['name'] as String
                : '${remote.length} 个条目',
            () => downloadInto(dir, remote, source: base),
          );
        },
      ),
      title: _ui(context, '本地文件'),
      iconAsset: 'assets/macos-icons/folder.png',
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

  Widget _transferDetails(FileTransferTask task, bool compact) {
    final label = Text(
      task.direction == '上传' && !task.finished && task.detail.isNotEmpty
          ? task.detail
          : task.label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    );
    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: LinearProgressIndicator(value: task.fraction ?? 0, minHeight: 5),
    );
    if (compact) {
      // Playground 侧栏可缩到 188px，进度条放到文件名下方，给取消按钮留出空间。
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [label, const SizedBox(height: 3), bar],
      );
    }
    return Row(
      children: [
        SizedBox(width: 92, child: label),
        const SizedBox(width: 8),
        Expanded(child: bar),
      ],
    );
  }

  /// 后台传输条：显示进度但**不挡操作**，可以边传边干别的。
  Widget _transfersStrip({required bool compact}) => Container(
    key: const ValueKey('file-transfers'),
    padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
    color: brandBlue.withValues(alpha: .07),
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
                  color: compact
                      ? Theme.of(context).colorScheme.primary
                      : brandBlue,
                ),
                const SizedBox(width: 6),
                Expanded(child: _transferDetails(task, compact)),
                const SizedBox(width: 8),
                SizedBox(
                  width: compact ? 38 : 54,
                  child: Text(
                    task.cancelled
                        ? '已取消'
                        : task.finished
                        ? (task.error == null ? '完成' : '失败')
                        : '${((task.fraction ?? 0) * 100).toStringAsFixed(0)}%',
                    style: TextStyle(
                      fontSize: 11,
                      color: compact
                          ? Theme.of(context).colorScheme.onSurface
                          : muted,
                    ),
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
    // 调用方的 run 只覆盖系统选择器，选完文件后在后台传输。
    if (!writable) return;
    final destination = path;
    final api = widget.api;
    final List<String> paths;
    if (folder) {
      final dir = await FilePicker.pickDirectory();
      if (dir == null || !mounted) return;
      paths = [localPathFrom(dir)];
    } else {
      final files = await FilePicker.pickFiles();
      if (!mounted || files.isEmpty) return;
      paths = files.map((f) => f.path ?? localPathFrom(f.uri)).toList();
    }
    if (!identical(widget.api, api)) return;
    unawaited(
      startTransfer(
        '上传',
        paths.length == 1 ? basename(paths.first) : '${paths.length} 个文件',
        () => uploadPaths(paths, destination: destination),
      ),
    );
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
    final transfer = _FileTransfer.forDownload(widget.api, target);
    final first = await transfer.download(0, probe: true);
    final total = first.total, version = first.version;
    final tag = sha256.convert(
      utf8.encode(
        jsonEncode([widget.api.profile.origin, target, total, version]),
      ),
    );
    final cache = File(
      '${(await getApplicationCacheDirectory()).path}/download-$tag.part',
    );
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
    final folder = await Directory(
      '${root.path}${Platform.pathSeparator}clipboard',
    ).create(recursive: true);
    final staged = await folder.createTemp('files-');
    var published = false;
    try {
      for (final item in items) {
        await fetchItem(item, base, staged);
      }
      check();
      final paths = [
        for (final item in items)
          '${staged.path}${Platform.pathSeparator}${item['name']}',
      ];
      if (!await Pasteboard.writeFiles(paths)) throw StateError('写入系统文件剪贴板失败');
      published = true;
      if (mounted) {
        final target = switch (defaultTargetPlatform) {
          TargetPlatform.windows => '文件资源管理器',
          TargetPlatform.macOS => 'Finder',
          _ => '本机文件管理器',
        };
        widget.notify('已下载并复制 ${items.length} 项，可在 $target 中粘贴');
      }
    } finally {
      if (!published) await staged.delete(recursive: true);
    }
  }

  Future<void> download(List<Map<String, dynamic>> items) async {
    // 下载现在跑在后台任务里，不需要等界面的 busy 结束；
    // 但必须确认当前目录在可写工作区内，否则提示而不是静默返回。
    if (items.isEmpty) return;
    final source = relative;
    final api = widget.api;
    if (source == null) {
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
    if (!mounted ||
        !identical(widget.api, api) ||
        folder == null ||
        folder.isEmpty) {
      return;
    }
    final target = folder;
    _lastDownloadDir = target;
    await startTransfer(
      '下载',
      label,
      () => downloadInto(target, items, source: source),
    );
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
    List<Map<String, dynamic>> items, {
    String? source,
  }) async {
    final base = source ?? relative;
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
          ? File('${data.path}/$raw')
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
      // Only the final name changes if a local file already exists.
      final name = await availableName(dest.path, raw);
      check();
      await staged.rename('${dest.path}/$name');
      widget.notify('已下载 $name 到 ${dest.path}');
    } finally {
      await temp.delete(recursive: true);
    }
  }

  /// 按当前排序列排序后的目录项。
  List<Map<String, dynamic>> get sortedRows {
    final list = [...rows];
    sortFiles(list);
    return list;
  }

  /// 是否处于「扩展选择」状态：按住 ⌘ / Ctrl / Shift 时点行只选不打开。
  bool get modifyingSelection =>
      HardwareKeyboard.instance.isMetaPressed ||
      HardwareKeyboard.instance.isControlPressed ||
      HardwareKeyboard.instance.isShiftPressed;

  Iterable<Map<String, dynamic>> get selectableRows =>
      rows.where((row) => row['kind'] == 'file' || row['kind'] == 'dir');

  @override
  void selectAllFiles(bool all) {
    if (busy || !writable) return;
    setState(() {
      selectionAnchor = null;
      selected.clear();
      if (all) {
        selected.addAll(selectableRows.map((row) => row['name'] as String));
      }
    });
  }

  void openParent() {
    if (navigationPath.isNotEmpty) {
      openDirectory((navigationPath.split('/')..removeLast()).join('/'));
    }
  }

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

  /// 图标视图：每个格子都能拖动和接收拖放。
  Widget iconGrid(List<Map<String, dynamic>> items) => GridView.builder(
    padding: const EdgeInsets.all(12),
    itemCount: items.length,
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 142,
      mainAxisExtent: 126,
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
                        !modifyingSelection &&
                        selected.length == 1 &&
                        selected.contains(name);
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
                    },
              // 双击打开；单击已选中的再进入重命名。
              onDoubleTap:
                  (writable ||
                          dir ||
                          (row["kind"] == "file" &&
                              canPreviewHome(path, name))) &&
                      !busy
                  ? () => run(() => openEntry(row, name))
                  : null,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                decoration: BoxDecoration(
                  color: picked
                      ? brandBlue.withValues(alpha: .14)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                padding: const EdgeInsets.all(8),
                child: Column(
                  children: [
                    Expanded(
                      child: Center(
                        child: fileIcon(row, path, size: 56, grid: true),
                      ),
                    ),
                    const SizedBox(height: 6),
                    fileName(name, style: const TextStyle(fontSize: 12)),
                    if (!dir)
                      Text(
                        _formatSize(row['bytes']),
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).hintColor,
                        ),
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
  String absolute(String relative) {
    if (!home.startsWith('/')) return relative;
    return "${home.replaceFirst(RegExp(r'/+$'), '')}/$relative";
  }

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

  Future<void> _openSelectedFiles(List<Map<String, dynamic>> files) async {
    final directory = path;
    for (final file in files) {
      if (!mounted || path != directory || busy) break;
      await run(() => openEntry(file, file['name'] as String));
      if (cancelled) break;
    }
  }

  /// 文件列表区域的快捷键：
  ///
  ///  * 回车：打开选中的多个文件，或打开唯一一项（目录进入、表格进表格编辑器、压缩包解压、其它预览）
  ///  * ⌘C / Ctrl+C：把选中项下载后写入本地文件剪贴板
  ///  * ⌘V / Ctrl+V：粘贴上传
  ///
  /// 只在列表子树内生效，文本框里的复制粘贴不受影响。
  KeyEventResult handleListKey(FocusNode node, KeyEvent event) {
    if (_quickLookFiles(event)) return KeyEventResult.handled;
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final editing =
        renaming != null ||
        FocusManager.instance.primaryFocus?.context
                ?.findAncestorWidgetOfExactType<EditableText>() !=
            null;
    if (defaultTargetPlatform == TargetPlatform.windows && !busy && !editing) {
      final action = switch ((
        event.logicalKey,
        keyboard.isControlPressed,
        keyboard.isAltPressed,
      )) {
        (LogicalKeyboardKey.arrowUp, false, true) => openParent,
        (LogicalKeyboardKey.keyA, true, false) when writable =>
          () => selectAllFiles(true),
        (LogicalKeyboardKey.f2, false, false)
            when writable && selected.length == 1 =>
          () => startRename(selected.single),
        (LogicalKeyboardKey.f5, false, false) => () => openDirectory(path),
        _ => null,
      };
      if (action != null &&
          !keyboard.isMetaPressed &&
          !keyboard.isShiftPressed) {
        action();
        return KeyEventResult.handled;
      }
    }
    if (keyboard.isAltPressed) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape && activeInput != null) {
      _showInput(null);
      return KeyEventResult.handled;
    }
    if (!busy &&
        (keyboard.isControlPressed || keyboard.isMetaPressed) &&
        !keyboard.isShiftPressed) {
      if (event.logicalKey == LogicalKeyboardKey.keyL) {
        _showInput(_FileInput.path);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyF) {
        _showInput(_FileInput.search);
        return KeyEventResult.handled;
      }
    }
    // 让文本框处理回车和复制粘贴，避免改名时下载文件或触发粘贴上传。
    if (editing) return KeyEventResult.ignored;
    final plain =
        !keyboard.isMetaPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isShiftPressed;
    if (plain &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      if (selected.length > 1) {
        final files = sortedRows
            .where((row) => selected.contains(row['name']))
            .toList();
        // Opening a directory or extracting an archive would change the list mid-batch.
        if (files.any(
          (row) =>
              row['kind'] != 'file' || isArchiveName(row['name'] as String),
        )) {
          return KeyEventResult.ignored;
        }
        unawaited(_openSelectedFiles(files));
        return KeyEventResult.handled;
      }
      if (selected.length != 1) return KeyEventResult.ignored;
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
    final api = widget.api;
    final fullPath = join(home, target);
    var saved = raw;
    _openFloatingEditor(
      context,
      (_, close) => ExcelEditorWindow(
        onClose: close,
        name: name,
        path: fullPath,
        bytes: raw,
        onSave: (bytes) async {
          await api.call({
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

  /// 固定打开时的排序、路径和服务器。每张图片只在需要显示时读取。
  void browseImages({String? start}) {
    final base = relative;
    if (base == null) return;
    final entries = sortedRows;
    final images = _serverImages(
      widget.api,
      base,
      entries,
      displayDirectory: home == '/' ? '/$path' : join(home, path),
    );
    if (images.isEmpty) return;
    final index = start == null ? 0 : images.indexWhere((i) => i.name == start);
    if (index < 0) return;
    openGalleryWindow(
      context,
      images: images,
      initialIndex: index,
      startInGrid: start == null,
      directory: base,
      showHidden: hidden,
      folders: [
        for (final row in entries)
          if (row case {'kind': 'dir', 'name': String name})
            if (_validFileName(name) && (hidden || !name.startsWith('.'))) name,
      ],
    );
  }

  Future<void> _playMedia(
    String name,
    String target,
    String ext, {
    bool homePreview = false,
  }) async {
    final stream = await openRemoteMedia(
      widget.api,
      target,
      ext,
      homePreview: homePreview,
    );
    // 已选择观影档案时读取同步进度；没有凭据 / 旧服务端 / 网络错误都
    // 返回无会话的结果，下面的播放参数与原来完全一致。
    final cinema = homePreview || widget.api is _SshWorkspace
        ? const CinemaPlaybackStart.none()
        : await CinemaPlayback.start(widget.api, target);
    // The native call stays pending until this particular window closes.
    const channel = MethodChannel('xingxun/preview');
    final url = stream.url.toString();
    Future<void> control(String action) async {
      try {
        await channel.invokeMethod<void>(action, url);
      } catch (error) {
        if (mounted) widget.notify(error.toString());
      }
    }

    Future<void> play() async {
      final player = registerMediaPlayer(
        name,
        onRestore: () => unawaited(control('restoreMedia')),
        onHide: () => unawaited(control('hideMedia')),
        onClose: () => unawaited(control('closeMedia')),
      );
      try {
        check();
        await channel.invokeMethod<void>('play', {
          'url': url,
          'name': name,
          'hls': stream.canTranscode ? '1' : '0',
          if (stream.hlsSource case final source?) ...{
            'durationMs': source.durationMs.toString(),
            'shortSide': source.shortSide.toString(),
          },
          'language': _english(context) ? 'en' : 'zh',
          if (cinema.sessionId case final session?) ...{
            'cinemaSession': session,
            'startSeconds': cinema.startSeconds.toString(),
          },
        });
      } catch (error) {
        if (mounted) widget.notify(error.toString());
      } finally {
        player.dispose();
        unawaited(CinemaPlayback.finish(cinema.sessionId));
        await stream.close();
      }
    }

    unawaited(play());
  }

  Future<void> previewHome(String name) async {
    valid(name);
    if (!canPreviewHome(path, name)) return;
    if (isGalleryImage(name)) {
      final images = _serverImages(
        widget.api,
        path,
        sortedRows.where(
          (row) => row['name'] is String && canPreviewHome(path, row['name']),
        ),
        homePreview: true,
        displayDirectory: join(home, path),
      );
      _showFileQuickLook(
        context,
        images,
        images.indexWhere((image) => image.name == name),
      );
      return;
    }
    final ext = extensionOf(name);
    if (Platform.isMacOS && mediaTypes.containsKey(ext)) {
      return _playMedia(name, join(path, name), ext, homePreview: true);
    }
    final data = await _readHomePreview(widget.api, join(path, name));
    check();
    final content = !binaryName(name) && data.length <= textEditLimit
        ? _decodeFileText(data)
        : null;
    if (content != null) {
      showFileWindow(
        name,
        FileCodeEditorWindow(
          name: name,
          path: join(join(home, path), name),
          initialText: content,
          onSave: null,
        ),
      );
    } else if (Platform.isMacOS) {
      await _nativePreview(name, data, join(join(home, path), name));
    } else {
      showFileWindow(
        name,
        FileUnsupportedWindow(name: name, path: join(join(home, path), name)),
      );
    }
  }

  Future<void> preview(String name) async {
    if (!writable) return previewHome(name);
    valid(name);
    if (isGalleryImage(name)) {
      browseImages(start: name);
      return;
    }
    final target = join(relative!, name);
    final ext = extensionOf(name);
    if (audioExtensions.contains(ext)) {
      final desktop = context.findAncestorStateOfType<_DesktopHomeState>();
      if (desktop != null && desktop._api == widget.api) {
        final queue = _serverSongs(relative!, sortedRows, showHidden: hidden);
        final start = queue.indexWhere((track) => track.path == target);
        if (start >= 0) {
          desktop._playRemoteMusic(queue, start);
        } else {
          widget.notify(_ui(context, '未找到可播放的音频'));
        }
        return;
      }
    }
    if (Platform.isMacOS && mediaTypes.containsKey(ext)) {
      return _playMedia(name, target, ext);
    }
    // 表格文件用内置的 xlsx 编辑器打开（可查看、改单元格并保存回去）。
    if (excelExtension.contains(extensionOf(name))) {
      await openSpreadsheet(name);
      return;
    }
    // 文本和代码文件在本机代码编辑器里打开。
    if (!binaryName(name)) {
      final raw = await readText(target);
      final content = raw == null ? null : _decodeFileText(raw);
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
      final data = await readWhole(target, 128 * 1024 * 1024);
      if (data == null) throw StateError('文件超过 128 MiB');
      check();
      await _nativePreview(name, data, join(home, target));
      return;
    }
    showFileWindow(
      '查看 $name',
      FileUnsupportedWindow(name: name, path: join(home, target)),
    );
  }

  Future<void> _nativePreview(String name, Uint8List data, String path) async {
    if (_embeddedDocument(name)) {
      if (mounted) {
        openDocumentFileWindow(context, name: name, path: path, bytes: data);
      }
      return;
    }
    final dir = await Directory.systemTemp.createTemp('xingxun-preview-');
    try {
      final f = await File('${dir.path}/$name').writeAsBytes(data);
      await const MethodChannel('xingxun/preview').invokeMethod('open', f.path);
    } finally {
      await dir.delete(recursive: true);
    }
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
    final found = <({String parent, Map<String, dynamic> row})>[];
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
          if (item['kind'] == 'file' && pattern.hasMatch(name)) {
            found.add((parent: dir, row: item));
          }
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
              for (final item in found)
                GestureDetector(
                  onSecondaryTapUp: (event) => showPathMenu(
                    event.globalPosition,
                    absolute(join(item.parent, item.row['name'])),
                  ),
                  child: ListTile(
                    leading: fileIcon(item.row, item.parent, size: 32),
                    title: Text('/${join(item.parent, item.row['name'])}'),
                    onTap: () => Navigator.pop(ctx, item.parent),
                  ),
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
      await navigate(result);
    }
  }

  Future<void> toggleHidden() async {
    final current = path;
    setState(() {
      hidden = !hidden;
      tree.clear();
    });
    // navigate 会一并加载已清空的父目录，无需逐级跳转。
    await navigate(current);
  }

  Widget tool(
    String label,
    IconData icon,
    VoidCallback? action, {
    bool danger = false,
    bool navigation = false,
  }) => IconButton(
    tooltip: _ui(context, label),
    onPressed: busy && !(navigation && canNavigate) ? null : action,
    icon: Icon(icon, size: 17),
    color: danger
        ? const Color(0xffd74b48)
        : Theme.of(context).colorScheme.onSurface.withValues(alpha: .66),
    style: IconButton.styleFrom(
      fixedSize: const Size.square(30),
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
    ),
  );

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
      retainVisibleSelection();
    });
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
    icon: Icon(
      icon,
      size: 17,
      color: selected ? Theme.of(context).colorScheme.primary : null,
    ),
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
    final colors = Theme.of(context).colorScheme;
    final secondary = colors.onSurface.withValues(alpha: .56);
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
        Container(
          height: 31,
          padding: EdgeInsets.only(left: min(depth, 5) * 9.0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (dir)
                IconButton(
                  tooltip: _ui(context, open ? '折叠目录' : '展开目录'),
                  onPressed: busy ? null : () => run(() => act('expand')),
                  constraints: const BoxConstraints.tightFor(
                    width: 20,
                    height: 31,
                  ),
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    open ? Icons.expand_more : Icons.chevron_right,
                    size: 16,
                    color: secondary,
                  ),
                )
              else
                const SizedBox(width: 20),
              Expanded(
                child: Draggable<String>(
                  data: full,
                  feedback: Material(
                    elevation: 4,
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 240),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: colors.onSurface),
                      ),
                    ),
                  ),
                  child: Tooltip(
                    message: join(home, full),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap:
                          busy ||
                              (!dir &&
                                  !writable &&
                                  !(row["kind"] == "file" &&
                                      canPreviewHome(parent, name)))
                          ? null
                          : () => run(() => act(dir ? 'enter' : 'preview')),
                      child: Row(
                        children: [
                          fileIcon(row, parent, size: 21),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              name,
                              style: TextStyle(
                                fontSize: 12,
                                letterSpacing: 0,
                                color: colors.onSurface,
                              ),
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
                child: PopupMenuButton<String>(
                  tooltip: _ui(context, '更多操作'),
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_horiz, size: 16, color: secondary),
                  enabled: !busy,
                  onSelected: (v) => run(() => act(v)),
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      height: 30,
                      value: 'insert',
                      child: _UiLabel('插入路径'),
                    ),
                    if (writable && !dir && (row['bytes'] ?? 0) <= chunk)
                      const PopupMenuItem(
                        height: 30,
                        value: 'edit',
                        child: _UiLabel('编辑文本'),
                      ),
                    if (writable)
                      const PopupMenuItem(
                        height: 30,
                        value: 'download',
                        child: _UiLabel('下载'),
                      ),
                    if (writable)
                      const PopupMenuItem(
                        height: 30,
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
    final eligible = selectableRows.toList();
    final crumbs = navigationPath.isEmpty
        ? <String>[]
        : navigationPath.split('/');
    final sorted = widget.insertPath == null ? sortedRows : rows;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final colors = Theme.of(context).colorScheme;
    final rule = dark ? Colors.white12 : const Color(0xffe4e4e4);

    Widget table(double width, {required double height}) => Column(
      children: [
        if (widget.insertPath != null)
          Container(
            margin: const EdgeInsets.only(top: 2, bottom: 3),
            padding: const EdgeInsets.symmetric(horizontal: 7),
            decoration: BoxDecoration(
              color: dark ? const Color(0xff414145) : Colors.white,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: colors.onSurface.withValues(alpha: .11),
              ),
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
                    height: 32,
                    child: Text(
                      i == 0 ? home : join(home, crumbs.take(i).join('/')),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              child: SizedBox(
                height: 27,
                child: Row(
                  children: [
                    entryIcon(path, 'dir', size: 19),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        crumbs.isEmpty
                            ? home
                            : crumbs.length == 1
                            ? join(home, crumbs.last)
                            : '… / ${crumbs.last}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: colors.onSurface,
                          fontSize: 12,
                          letterSpacing: 0,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Icon(Icons.unfold_more, size: 15, color: colors.onSurface),
                  ],
                ),
              ),
            ),
          ),
        if (widget.insertPath != null)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              treeAction('刷新', Icons.refresh_rounded, () => navigate(path)),
              treeAction(
                '上传文件',
                Icons.file_upload_outlined,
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
        if (transfers.isNotEmpty)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: height * .24),
            child: SingleChildScrollView(
              primary: false,
              child: _transfersStrip(compact: widget.insertPath != null),
            ),
          ),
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
                onPressed: () {
                  setState(() => cancelled = true);
                  _navigation?.request.cancel();
                },
                child: const _UiLabel('取消'),
              ),
            ],
          ),
        ],
        if (widget.insertPath == null && !iconView)
          finderHeader(eligible.length, width)
        else
          Divider(height: 1, color: rule),
        Expanded(
          child: blankDropTarget(
            blankSurface(
              rows.isEmpty
                  ? Center(
                      child: _UiLabel(
                        busy ? '读取中…' : '此目录为空',
                        style: TextStyle(
                          fontSize: 13,
                          color: Theme.of(context).hintColor,
                        ),
                      ),
                    )
                  : widget.insertPath != null
                  ? ListView(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      children: playgroundEntries(path, 0),
                    )
                  : marqueeArea(
                      iconView ? iconGrid(sorted) : finderList(sorted, width),
                    ),
            ),
          ),
        ),
        if (widget.insertPath == null) ...[
          Divider(height: 1, color: rule),
          finderFooter(width, crumbs, picked),
        ],
      ],
    );
    if (widget.insertPath != null) {
      return dropSurface(
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: LayoutBuilder(
            builder: (_, c) => table(c.maxWidth, height: c.maxHeight),
          ),
        ),
      );
    }
    final chrome = context
        .dependOnInheritedWidgetOfExactType<_MacWindowToolbar>();
    return Material(
      color: dark ? const Color(0xff242427) : Colors.white,
      borderRadius: chrome != null
          ? BorderRadius.zero
          : BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: LayoutBuilder(
        builder: (_, bounds) {
          final treeVisible =
              bounds.maxWidth >= 510 && (showTree ?? bounds.maxWidth >= 620);
          final sidebarWidth = treeVisible
              ? (bounds.maxWidth * .225).clamp(166.0, 206.0)
              : 0.0;
          return dropSurface(
            Focus(
              focusNode: _pasteFocus,
              autofocus: true,
              onKeyEvent: handleListKey,
              child: Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (_) {
                  final focused = FocusManager.instance.primaryFocus?.context;
                  if (focused?.findAncestorWidgetOfExactType<EditableText>() ==
                          null &&
                      !_pasteFocus.hasFocus) {
                    _pasteFocus.requestFocus();
                  }
                },
                child: Column(
                  children: [
                    finderToolbar(
                      bounds.maxWidth,
                      sidebarWidth,
                      chrome,
                      crumbs,
                      eligible,
                      picked,
                    ),
                    Expanded(
                      child: Row(
                        children: [
                          if (treeVisible)
                            SizedBox(
                              width: sidebarWidth,
                              child: finderSidebar(),
                            ),
                          Expanded(
                            child: LayoutBuilder(
                              builder: (_, c) =>
                                  table(c.maxWidth, height: c.maxHeight),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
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
