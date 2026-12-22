part of 'main.dart';

/// One request at a time bounds memory and leaves room for input and video
/// between chunks. Neither peer supplies a destination path to the other.
class DesktopFileClipboard {
  DesktopFileClipboard(
    this.request, {
    required this.cache,
    required this.publish,
  });
  final Future<Map<String, dynamic>> Function(Map<String, Object> message)
  request;
  final Future<Directory> Function() cache;
  final Future<bool> Function(List<String>) publish;
  static const chunkSize = 384 * 1024;
  static const maxBytes = 1024 * 1024 * 1024;

  static void _checkName(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[/\\\x00]')) ||
        (Platform.isWindows && name.contains(':'))) {
      throw StateError('无效的剪贴板文件名');
    }
  }

  Future<int> upload(
    List<String> paths,
    void Function(int, int) progress,
  ) async {
    if (paths.isEmpty) return 0;
    if (paths.length > 128) throw StateError('一次最多复制 128 个文件');
    final files = <({File file, String name, int size})>[];
    var total = 0;
    for (final path in paths) {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw StateError('仅支持普通文件，不支持文件夹和链接');
      }
      final file = File(path);
      final name = file.uri.pathSegments.last;
      _checkName(name);
      final size = await file.length();
      total += size;
      if (total > maxBytes) throw StateError('单次复制上限为 1 GiB');
      files.add((file: file, name: name, size: size));
    }
    var done = 0;
    await request({'op': 'begin'});
    for (final item in files) {
      await request({'op': 'file', 'name': item.name, 'size': item.size});
      final input = await item.file.open();
      try {
        var left = item.size;
        while (left > 0) {
          final bytes = await input.read(min(left, chunkSize));
          if (bytes.isEmpty) throw StateError('源文件已变化，请重新复制');
          await request({'op': 'chunk', 'data': base64Encode(bytes)});
          done += bytes.length;
          left -= bytes.length;
          progress(done, total);
        }
      } finally {
        await input.close();
      }
    }
    await request({'op': 'commit', 'count': files.length});
    return files.length;
  }

  Future<int> download(void Function(int, int) progress) async {
    final reply = await request({'op': 'copy'});
    final files = reply['files'] as List;
    if (files.isEmpty) return 0;
    if (files.length > 128) throw StateError('一次最多复制 128 个文件');
    var total = 0;
    for (final item in files) {
      _checkName(item['name'] as String);
      final size = item['size'] as int;
      if (size < 0 || size > maxBytes - total) {
        throw StateError('单次复制上限为 1 GiB');
      }
      total += size;
    }
    final root = await cache();
    final staged = await root.createTemp('desktop-files-');
    final paths = <String>[];
    var published = false;
    var done = 0;
    try {
      for (final (index, item) in files.indexed) {
        final file = File(
          '${staged.path}${Platform.pathSeparator}${item["name"]}',
        );
        await file.create(exclusive: true);
        final out = await file.open(mode: FileMode.write);
        try {
          var left = item['size'] as int;
          while (left > 0) {
            final result = await request({'op': 'read', 'index': index});
            final bytes = base64Decode(result['data'] as String);
            if (bytes.isEmpty || bytes.length > min(chunkSize, left)) {
              throw StateError('远端文件数据不完整');
            }
            await out.writeFrom(bytes);
            left -= bytes.length;
            done += bytes.length;
            progress(done, total);
          }
        } finally {
          await out.close();
        }
        paths.add(file.path);
      }
      await request({'op': 'reset'});
      published = await publish(paths);
      if (!published) throw StateError('写入本机文件剪贴板失败');
      return paths.length;
    } finally {
      if (!published) await staged.delete(recursive: true);
    }
  }
}

extension _MacClipboard on NativeDesktopClient {
  Future<Map<String, dynamic>> _clipRequest(Map<String, Object> message) async {
    if (_closed || !fileClipboard) throw StateError('远程剪贴板不可用');
    final pending = Completer<Map<String, dynamic>>();
    _clipReply = pending;
    _send({'t': 'fileClipboard', 'id': ++_clipId, ...message});
    try {
      final reply = await pending.future.timeout(const Duration(seconds: 30));
      if (reply['error'] case final String error) throw StateError(error);
      return reply;
    } finally {
      _clipReply = null;
    }
  }

  Future<void> transferFiles({
    required bool upload,
    bool shortcut = false,
  }) async {
    if (_closed || _transferring) return;
    _transferring = true;
    final direction = upload ? '正在发送到远端' : '正在复制到本机';
    void progress(int done, int total) =>
        _clipStatus?.call('$direction  ${(100 * done / total).floor()}%');
    final clip = DesktopFileClipboard(
      _clipRequest,
      cache: () async {
        final cache = await getApplicationCacheDirectory();
        return Directory('${cache.path}${Platform.pathSeparator}clipboard')
            .create(recursive: true);
      },
      publish: (paths) async => !_closed && await Pasteboard.writeFiles(paths),
    );
    try {
      final paths = upload ? await readClipboardPaths() : <String>[];
      if (upload && paths.isEmpty) {
        if (shortcut) {
          await _clipRequest({'op': 'paste'});
        } else {
          _clipStatus?.call('请先在本机复制文件');
        }
        return;
      }
      _clipStatus?.call('$direction…');
      final count = upload
          ? await clip.upload(paths, progress)
          : await clip.download(progress);
      _clipStatus?.call(
        count == 0
            ? (shortcut ? '' : '请先在远端选中文件')
            : upload
            ? '已发送 $count 个文件并请求远端粘贴'
            : '已复制 $count 个文件，可在本机粘贴',
      );
    } catch (error) {
      if (!_closed) {
        _send({'t': 'fileClipboard', 'id': ++_clipId, 'op': 'reset'});
      }
      _clipStatus?.call(error.toString().replaceFirst('Bad state: ', ''));
    } finally {
      _transferring = false;
    }
  }
}
