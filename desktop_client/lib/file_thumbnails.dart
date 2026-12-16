part of 'main.dart';

const _thumbnailLimit = 16 * 1024 * 1024;

bool _canPreviewImage(String name, Object? size) {
  final dot = name.lastIndexOf('.');
  return dot > 0 &&
      imageFileExtensions.contains(name.substring(dot + 1).toLowerCase()) &&
      size is int &&
      size > 0 &&
      size <= _thumbnailLimit;
}

extension _FinderThumbnails on _FilesPanelState {
  Widget fileIcon(
    Map<String, dynamic> row,
    String parent, {
    required double size,
    bool grid = false,
  }) {
    final name = row['name'] as String;
    final fallback = entryIcon(name, row['kind'], size: size);
    final base = relativeToWorkspace(parent);
    if (base == null ||
        row['kind'] != 'file' ||
        !_canPreviewImage(name, row['bytes'])) {
      return fallback;
    }
    try {
      valid(name);
    } on StateError {
      return fallback;
    }
    final api = widget.api;
    final target = join(base, name);
    final length = row['bytes'] as int;
    return thumbnails.icon(
      entry: row,
      identity: (api, target, length, row['modified']),
      name: name,
      read: (active) => _readRemoteThumbnail(api, target, length, active),
      size: grid ? 72 : size,
      grid: grid,
      fallback: fallback,
    );
  }
}

// 仅使用工作区内的加密读取接口，不为自动预览分配下载令牌。
Future<Uint8List> _readRemoteThumbnail(
  ServerApi api,
  String path,
  int length,
  bool Function() active,
) async {
  const chunk = _FilesPanelState.chunk;
  if (length <= chunk) {
    final reply = await api.call({'op': 'read', 'path': path});
    final bytes = base64Decode(reply['data'] as String);
    if (bytes.length != length) throw const FormatException('图片大小已更改');
    return bytes;
  }
  final buffer = BytesBuilder(copy: false);
  String? version;
  while (buffer.length < length) {
    if (!active()) throw StateError('已取消');
    final reply = await api.call({
      'op': 'range',
      'path': path,
      'offset': buffer.length,
    });
    version ??= reply['version'] as String;
    if (reply['total'] != length || reply['version'] != version) {
      throw const FormatException('图片已更改');
    }
    final bytes = base64Decode(reply['data'] as String);
    if (bytes.length != min(chunk, length - buffer.length)) {
      throw const FormatException('图片分块不完整');
    }
    buffer.add(bytes);
  }
  return buffer.takeBytes();
}

Future<Uint8List> _readLocalThumbnail(_LocalEntry entry) async {
  if (await FileSystemEntity.type(entry.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw StateError('仅支持普通文件');
  }
  final handle = await File(entry.path).open();
  try {
    if (await handle.length() != entry.size) throw StateError('图片已更改');
    return await handle.read(entry.size);
  } finally {
    await handle.close();
  }
}

/// 每个面板最多同时读取、解码两张图片。切换视图复用同一条目，
/// 刷新目录会换新条目。Flutter 图片缓存只持有不透明的键和缩小后的首帧。
class _FileThumbnails {
  final _sources = Expando<_ThumbnailSource>();
  final _waiting = <Completer<void>>[];
  int _running = 0;

  Widget icon({
    required Object entry,
    required Object identity,
    required String name,
    required Future<Uint8List> Function(bool Function()) read,
    required double size,
    required Widget fallback,
    bool grid = false,
  }) {
    var source = _sources[entry];
    if (source == null || source.identity != identity) {
      source = _sources[entry] = _ThumbnailSource(this, identity, read);
    }
    return _FileThumbnail(source, name, size, grid, fallback);
  }

  Future<ImageInfo> load(
    _ThumbnailSource source,
    ImageDecoderCallback decode,
  ) async {
    if (_running >= 2) {
      final slot = Completer<void>();
      _waiting.add(slot);
      await slot.future;
    } else {
      _running++;
    }
    try {
      if (!source.active()) throw StateError('已取消');
      final task = source.task = _ImageRequest();
      final Uint8List bytes;
      try {
        bytes = await task.run(() => source.read(source.active));
      } finally {
        source.task = null;
      }
      if (!source.active()) throw StateError('已取消');
      final codec = await decode(
        await ui.ImmutableBuffer.fromUint8List(bytes),
        getTargetSize: (w, h) {
          if (w * h > 64 * 1024 * 1024) throw const FormatException('图片像素超限');
          const edge = 224;
          if (max(w, h) <= edge) return const ui.TargetImageSize();
          return w >= h
              ? ui.TargetImageSize(width: edge)
              : ui.TargetImageSize(height: edge);
        },
      );
      try {
        return ImageInfo(image: (await codec.getNextFrame()).image);
      } finally {
        codec.dispose();
      }
    } finally {
      if (_waiting.isEmpty) {
        _running--;
      } else {
        _waiting.removeAt(0).complete();
      }
    }
  }
}

class _ThumbnailSource {
  _ThumbnailSource(this.pool, this.identity, this.read);
  final _FileThumbnails pool;
  final Object identity;
  final Future<Uint8List> Function(bool Function()) read;
  final Object id = Object();
  _ImageRequest? task;
  int users = 0;
  bool active() => users > 0;
}

class _ThumbnailProvider extends ImageProvider<Object> {
  const _ThumbnailProvider(this.source);
  final _ThumbnailSource source;

  @override
  Future<Object> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(source.id);

  @override
  ImageStreamCompleter loadImage(Object key, ImageDecoderCallback decode) {
    final result = OneFrameImageStreamCompleter(
      source.pool.load(source, decode),
    );
    result.addEphemeralErrorListener((_, _) => imageCache.evict(key));
    return result;
  }
}

class _FileThumbnail extends StatefulWidget {
  _FileThumbnail(this.source, this.name, this.size, this.grid, this.fallback)
    : super(key: ObjectKey(source));

  final _ThumbnailSource source;
  final String name;
  final double size;
  final bool grid;
  final Widget fallback;

  @override
  State<_FileThumbnail> createState() => _FileThumbnailState();
}

class _FileThumbnailState extends State<_FileThumbnail> {
  late final provider = _ThumbnailProvider(widget.source);

  @override
  void initState() {
    super.initState();
    widget.source.users++;
  }

  @override
  void dispose() {
    if (--widget.source.users == 0) widget.source.task?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final grid = widget.grid;
    final fallback = Center(child: widget.fallback);
    return SizedBox(
      width: grid ? 106 : widget.size,
      height: widget.size,
      child: Image(
        key: ValueKey('file-thumbnail-${widget.name}'),
        image: provider,
        semanticLabel: widget.name,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => fallback,
        frameBuilder: (_, child, frame, _) {
          if (frame == null) return fallback;
          final radius = BorderRadius.circular(grid ? 5 : 3);
          return Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: radius,
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x29000000),
                    blurRadius: 3,
                    offset: Offset(0, 1),
                  ),
                ],
              ),
              child: Padding(
                padding: const EdgeInsets.all(1.5),
                child: ClipRRect(
                  borderRadius: radius - BorderRadius.circular(1),
                  child: FittedBox(child: child),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
