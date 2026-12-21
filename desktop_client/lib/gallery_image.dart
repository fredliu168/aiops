part of 'main.dart';

const galleryImageLimit = 128 * 1024 * 1024;
const _imageTooLarge = '图片超过 128 MiB';

bool isGalleryImage(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 &&
      imageFileExtensions.contains(name.substring(dot + 1).toLowerCase());
}

bool _isGalleryRow(Map<String, dynamic> row) {
  final name = row['name'];
  return row['kind'] == 'file' &&
      name is String &&
      _validFileName(name) &&
      isGalleryImage(name);
}

/// Read-only previews use home-relative paths and never mint write or transfer tokens.
Future<Uint8List> _readHomePreview(ServerApi api, String path) async {
  final data = BytesBuilder(copy: false);
  int? size;
  String? version;
  do {
    final page = await api.call({
      'op': 'homepreview',
      'path': path,
      'offset': data.length,
    });
    size ??= page['total'] as int;
    version ??= page['version'] as String;
    if (size < 0 || size > galleryImageLimit) {
      throw StateError('预览文件超过 128 MiB');
    }
    if (page['total'] != size || page['version'] != version) {
      throw StateError('文件已更改，请重新打开');
    }
    final chunk = base64Decode(page['data'] as String);
    if (chunk.length != min(_FileTransfer.chunk, size - data.length)) {
      throw StateError('文件分块不完整');
    }
    data.add(chunk);
  } while (data.length < size);
  return data.takeBytes();
}

List<GalleryImage> _serverImages(
  ServerApi api,
  String directory,
  Iterable<Map<String, dynamic>> rows, {
  String? displayDirectory,
  bool homePreview = false,
}) {
  final prefix = displayDirectory ?? '/$directory';
  return rows.where(_isGalleryRow).map((row) {
    final name = row['name'] as String;
    final target = directory.isEmpty ? name : '$directory/$name';
    // 大目录里绝大多数照片只会显示缩略图，首次查看原图时再创建传输对象。
    late final transfer = _FileTransfer.forDownload(api, target);
    return GalleryImage(
        name: name,
        path: prefix.endsWith('/') ? '$prefix$name' : '$prefix/$name',
        size: row['bytes'] as num?,
        read: () => homePreview
            ? _readHomePreview(api, target)
            : transfer.readGalleryImage(),
      )
      .._thumbnail = () =>
          _RemoteThumbnails.of(api, home: homePreview).source(target, row);
  }).toList();
}

/// 路径只用于显示。读文件的方式由打开图片的窗口提供，不依赖文件管理的当前目录。
class GalleryImage {
  GalleryImage({
    required this.name,
    required this.path,
    required this.read,
    this.size,
  });

  final String name, path;
  final num? size;
  final Future<Uint8List> Function() read;

  // 仅在网格或胶片带真正显示时才创建缩略图请求。
  _ThumbnailSource Function()? _thumbnail;

  // 不用路径作缓存键，避免不同服务器或重新打开的同名文件共用旧图。
  final Object _id = Object();
}

/// 同一扇窗的胶片带、网格和大图共用正在读取的文件。限制并发和原始字节缓存，
/// 防止滚动远程目录时同时下载大量文件。
class _GalleryLoader {
  static const _budget = 48 * 1024 * 1024;
  final _bytes = <GalleryImage, Uint8List>{};
  final _loading = <GalleryImage, Future<Uint8List>>{};
  final _waiting = <GalleryImage, Completer<Uint8List>>{};
  final _priority = <GalleryImage>{};
  final _visible = <GalleryImage, int>{};
  final _requests = <GalleryImage, _ImageRequest>{};
  int _used = 0, _running = 0;

  void attach(GalleryImage image) =>
      _visible[image] = (_visible[image] ?? 0) + 1;
  void detach(GalleryImage image) {
    final count = _visible[image]! - 1;
    if (count == 0) {
      _visible.remove(image);
      _requests[image]?.cancel();
    } else {
      _visible[image] = count;
    }
  }

  Future<Uint8List> load(GalleryImage image, bool thumbnail) {
    final hit = _bytes.remove(image);
    if (hit != null) {
      _bytes[image] = hit;
      return SynchronousFuture(hit);
    }
    final result = _loading.putIfAbsent(image, () {
      final pending = _waiting[image] = Completer<Uint8List>();
      // 等胶片带和大图布局完成，再优先读取选中的大图。
      scheduleMicrotask(_pump);
      return pending.future;
    });
    if (!thumbnail && _waiting.containsKey(image)) {
      _priority.add(image);
      _pump();
    }
    return result;
  }

  void _pump() {
    while (_waiting.isNotEmpty && _running < (_priority.isEmpty ? 2 : 3)) {
      final image = _priority.lastOrNull ?? _waiting.keys.first;
      _priority.remove(image);
      final pending = _waiting.remove(image)!;
      _running++;
      pending.complete(
        _read(image).whenComplete(() {
          _loading.remove(image);
          _running--;
          _pump();
        }),
      );
    }
  }

  Future<Uint8List> _read(GalleryImage image) async {
    if (!_visible.containsKey(image)) throw StateError('已取消');
    final request = _requests[image] = _ImageRequest();
    final Uint8List bytes;
    try {
      bytes = await request.run(image.read);
    } finally {
      _requests.remove(image);
    }
    if (bytes.length > galleryImageLimit) throw StateError(_imageTooLarge);
    if (bytes.length <= _budget) {
      while (_used + bytes.length > _budget || _bytes.length >= 32) {
        discard(_bytes.keys.first);
      }
      _used += bytes.length;
      _bytes[image] = bytes;
    }
    return bytes;
  }

  void discard(GalleryImage image) {
    _used -= _bytes.remove(image)?.length ?? 0;
  }
}

/// Flutter 的解码缓存只保留不透明标识，避免把服务器连接和原始大文件留在缓存里。
class _GalleryProvider extends ImageProvider<(Object, bool)> {
  const _GalleryProvider(this.loader, this.image, this.thumbnail);

  final _GalleryLoader loader;
  final GalleryImage image;
  final bool thumbnail;

  @override
  Future<(Object, bool)> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture((image._id, thumbnail));

  @override
  ImageStreamCompleter loadImage(
    (Object, bool) key,
    ImageDecoderCallback decode,
  ) {
    final stream = MultiFrameImageStreamCompleter(
      codec: _decode(decode),
      scale: 1,
    );
    stream.addEphemeralErrorListener((_, _) {
      imageCache.evict(key);
      loader.discard(image);
    });
    return stream;
  }

  Future<ui.Codec> _decode(ImageDecoderCallback decode) async {
    final bytes = await loader.load(image, thumbnail);
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    return decode(
      buffer,
      getTargetSize: (width, height) {
        final limit = thumbnail ? 384 : 5120;
        if (max(width, height) <= limit) return const ui.TargetImageSize();
        return width >= height
            ? ui.TargetImageSize(width: limit)
            : ui.TargetImageSize(height: limit);
      },
    );
  }
}

class _GalleryPicture extends StatefulWidget {
  _GalleryPicture(
    this.loader,
    this.image, {
    this.thumbnail = false,
    this.onReady,
  }) : super(key: ValueKey((loader, image, thumbnail)));

  final _GalleryLoader loader;
  final GalleryImage image;
  final bool thumbnail;
  final VoidCallback? onReady;

  @override
  State<_GalleryPicture> createState() => _GalleryPictureState();
}

class _GalleryPictureState extends State<_GalleryPicture> {
  bool ready = false;
  int retry = 0;
  late final _ThumbnailSource? remote = widget.thumbnail
      ? widget.image._thumbnail?.call()
      : null;

  late final ImageProvider provider = remote == null
      ? _GalleryProvider(widget.loader, widget.image, widget.thumbnail)
      : _ThumbnailProvider(remote!);

  @override
  void initState() {
    super.initState();
    if (remote != null) {
      remote!.attach();
    } else {
      widget.loader.attach(widget.image);
    }
  }

  @override
  void dispose() {
    if (remote != null) {
      remote!.detach();
    } else {
      widget.loader.detach(widget.image);
    }
    super.dispose();
  }

  void _ready() {
    if (ready || widget.onReady == null) return;
    ready = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onReady?.call();
    });
  }

  @override
  Widget build(BuildContext context) {
    final small = widget.thumbnail;
    return Image(
      key: ValueKey(retry),
      image: provider,
      fit: small ? BoxFit.cover : BoxFit.contain,
      width: double.infinity,
      height: double.infinity,
      filterQuality: FilterQuality.medium,
      frameBuilder: (_, child, frame, _) {
        if (frame != null) {
          _ready();
          return child;
        }
        if (small) return const SizedBox.expand();
        const loading = Center(
          child: SizedBox.square(
            dimension: 24,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        );
        // 大图传输期间立即显示已有的首帧，避免快速翻页时额外请求缩略图。
        final cached = widget.image._thumbnail?.call();
        if (cached == null || !imageCache.containsKey(cached.id)) {
          return loading;
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            Image(
              image: _ThumbnailProvider(cached),
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
            loading,
          ],
        );
      },
      errorBuilder: (context, error, _) {
        _ready();
        if (small) {
          return Tooltip(
            message: error is StateError
                ? _ui(context, error.message)
                : _ui(context, '无法显示缩略图'),
            child: const Center(
              child: Icon(Icons.broken_image_outlined, color: muted),
            ),
          );
        }
        final message = error is StateError ? error.message : '无法显示此图片';
        return Center(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.broken_image_outlined, size: 32, color: muted),
                const SizedBox(height: 8),
                Text(
                  _ui(context, message),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                if (message != _imageTooLarge && widget.onReady == null)
                  TextButton(
                    onPressed: () => setState(() => retry++),
                    child: const _UiLabel('重试'),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
