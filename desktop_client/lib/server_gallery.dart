part of 'main.dart';

/// 文件管理已加载的目录快照。目录相对工作区，图片保持文件列表的排序。
class GalleryAlbum {
  const GalleryAlbum({
    required this.images,
    required this.index,
    required this.startInGrid,
    required this.directory,
    required this.folders,
    required this.showHidden,
  });

  final List<GalleryImage> images;
  final int index;
  final bool startInGrid, showHidden;
  final String directory;
  final List<String> folders;
}

/// 从当前连接的工作目录进入，目录和下载均使用相同的相对路径。
class ServerGalleryPanel extends StatefulWidget {
  const ServerGalleryPanel({
    super.key,
    required this.api,
    required this.serverName,
    this.initialAlbum,
  });

  final ServerApi api;
  final String serverName;
  final GalleryAlbum? initialAlbum;

  @override
  State<ServerGalleryPanel> createState() => _ServerGalleryPanelState();
}

class _ServerGalleryPanelState extends State<ServerGalleryPanel> {
  // 只保留当前路径上各级目录的子目录名，不把旧相册或图片数据留在侧栏。
  final _children = <String, List<String>>{};
  List<String> path = const [];
  List<String> folders = [];
  List<String> siblings = const [];
  List<GalleryImage> images = [];
  final _preview = <String>{};
  String? _after;
  _ImageRequest? _listing;
  bool get loading => _listing != null;
  bool showHidden = false;
  String? error;
  int album = 0;
  int initialIndex = 0;
  bool startInGrid = true;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(ServerGalleryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.api, oldWidget.api) ||
        widget.initialAlbum != oldWidget.initialAlbum) {
      _start();
    }
  }

  void _start() {
    _children.clear();
    final initial = widget.initialAlbum;
    showHidden = initial?.showHidden ?? false;
    final dir = initial?.directory ?? '';
    _open(dir.isEmpty ? const [] : dir.split('/'), initial: initial);
  }

  @override
  void dispose() {
    _listing?.cancel();
    super.dispose();
  }

  void _open(List<String> destination, {GalleryAlbum? initial}) {
    _listing?.cancel();
    final dir = destination.join('/');
    setState(() {
      album++;
      _listing = null;
      error = null;
      initialIndex = initial?.index ?? 0;
      startInGrid = initial?.startInGrid ?? true;
      path = destination;
      _after = null;
      _preview.clear();
      _children.removeWhere(
        (key, _) => key.isNotEmpty && !dir.startsWith('$key/'),
      );
      final parent = path.take(max(0, path.length - 1)).join('/');
      siblings = path.isEmpty
          ? const []
          : (_children[parent] ?? const <String>[])
                .where(
                  (name) =>
                      name != path.last &&
                      (showHidden || !name.startsWith('.')),
                )
                .toList();
      folders = initial?.folders ?? [];
      _children[dir] = folders;
      images = initial?.images ?? [];
    });
    if (initial == null) _load();
  }

  Future<void> _load() async {
    final request = _ImageRequest(timeoutMessage: '目录读取超时');
    final dir = path.join('/');
    setState(() {
      error = null;
      _listing = request;
    });

    void check() {
      if (!mounted || _listing != request) throw StateError('操作已取消');
    }

    try {
      await request.run(() async {
        await for (final page in _directoryPages(
          widget.api,
          dir,
          hideHidden: !showHidden,
          check: check,
          previewFolders: true,
          after: _after,
        )) {
          check();
          final photos = _serverImages(widget.api, dir, page.entries);
          final children = <String>[];
          // 新服务器在首批结果里附带子目录名，旧服务器仍按页发现目录。
          for (final name in page.folders) {
            if (_validFileName(name) &&
                (showHidden || !name.startsWith('.')) &&
                _preview.add(name)) {
              children.add(name);
            }
          }
          for (final row in page.entries) {
            final name = row['name'];
            if (row['kind'] == 'dir' &&
                name is String &&
                _validFileName(name) &&
                !_preview.remove(name)) {
              children.add(name);
            }
          }
          _after = page.next;
          if (children.isEmpty && photos.isEmpty) continue;
          setState(() {
            folders = _mergePage(folders, children, (name) => name);
            _children[dir] = folders;
            images = _mergePage(images, photos, (photo) => photo.name);
          });
        }
      });
    } catch (e) {
      if (!mounted || _listing != request) return;
      error = e.toString().replaceFirst('Bad state: ', '');
    } finally {
      if (mounted && _listing == request) setState(() => _listing = null);
    }
  }

  // 服务器按原始文件名分页，图库忽略大小写。通常只需追加，跨页乱序才归并。
  List<T> _mergePage<T>(
    List<T> current,
    List<T> page,
    String Function(T) name,
  ) {
    if (page.isEmpty) return current;
    int compare(T a, T b) {
      final left = name(a), right = name(b);
      final byName = left.toLowerCase().compareTo(right.toLowerCase());
      return byName == 0 ? left.compareTo(right) : byName;
    }

    page.sort(compare);
    if (current.isEmpty || compare(current.last, page.first) <= 0) {
      return current..addAll(page);
    }
    final merged = <T>[];
    var i = 0;
    for (final entry in page) {
      while (i < current.length && compare(current[i], entry) <= 0) {
        merged.add(current[i++]);
      }
      merged.add(entry);
    }
    return merged..addAll(current.skip(i));
  }

  Future<void> _goToFolder() async {
    final form = GlobalKey<FormState>();
    var value = '/${path.join('/')}';
    List<String> segments() =>
        value.split('/').where((s) => s.isNotEmpty).toList();
    final destination = await showMacDialog<List<String>>(
      context: context,
      builder: (ctx) {
        void submit() {
          if (form.currentState!.validate()) Navigator.pop(ctx, segments());
        }

        return MacDialog(
          title: const _UiLabel('转到目录'),
          content: Form(
            key: form,
            child: TextFormField(
              key: const Key('gallery-location'),
              autofocus: true,
              initialValue: value,
              decoration: InputDecoration(labelText: _ui(ctx, '工作目录')),
              onChanged: (text) => value = text,
              onFieldSubmitted: (_) => submit(),
              validator: (_) =>
                  value.isNotEmpty && segments().every(_validFileName)
                  ? null
                  : _ui(ctx, '请输入工作目录内的路径'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const _UiLabel('取消'),
            ),
            FilledButton(onPressed: submit, child: const _UiLabel('前往')),
          ],
        );
      },
    );
    if (mounted && destination != null) _open(destination);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Material(
      color: dark ? const Color(0xff1c1c1e) : Colors.white,
      child: Column(
        children: [
          _navigation(),
          const Divider(height: 1),
          Expanded(
            child: LayoutBuilder(
              builder: (context, area) {
                final narrow = area.maxWidth < 590;
                return Flex(
                  direction: narrow ? Axis.vertical : Axis.horizontal,
                  children: [
                    if (folders.isNotEmpty || siblings.isNotEmpty)
                      SizedBox(
                        width: narrow ? null : 184,
                        height: narrow ? 44 : null,
                        child: Material(
                          color: dark
                              ? const Color(0xff29292c)
                              : const Color(0xfff1f1f4),
                          child: ListView.builder(
                            key: ValueKey(path.join('/')),
                            scrollDirection: narrow
                                ? Axis.horizontal
                                : Axis.vertical,
                            padding: const EdgeInsets.all(5),
                            itemExtent: narrow ? 142 : 34,
                            itemCount:
                                folders.length +
                                (siblings.isEmpty ? 0 : 1 + siblings.length),
                            itemBuilder: (_, index) {
                              if (index < folders.length) {
                                return _folder(folders[index]);
                              }
                              if (index == folders.length) {
                                return const Align(
                                  alignment: Alignment.centerLeft,
                                  child: Padding(
                                    padding: EdgeInsets.only(left: 10),
                                    child: _UiLabel(
                                      '同级目录',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: muted,
                                      ),
                                    ),
                                  ),
                                );
                              }
                              return _folder(
                                siblings[index - folders.length - 1],
                                sibling: true,
                              );
                            },
                          ),
                        ),
                      ),
                    Expanded(child: _content()),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _navigation() => SizedBox(
    height: 42,
    child: Row(
      children: [
        IconButton(
          tooltip: _ui(context, '上一级'),
          onPressed: path.isEmpty
              ? null
              : () => _open(path.sublist(0, path.length - 1)),
          icon: const Icon(Icons.arrow_upward_rounded, size: 18),
        ),
        const Icon(Icons.dns_outlined, size: 17, color: _photoBlue),
        const SizedBox(width: 6),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 120),
          child: Tooltip(
            message: widget.serverName,
            child: Text(
              widget.serverName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              reverse: true,
              child: Row(
                children: [
                  for (int i = 0; i <= path.length; i++) ...[
                    const Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: muted,
                    ),
                    InkWell(
                      onTap: i == path.length
                          ? null
                          : () => _open(path.sublist(0, i)),
                      borderRadius: BorderRadius.circular(5),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 6,
                        ),
                        child: Text(
                          i == 0 ? _ui(context, '工作目录') : path[i - 1],
                          style: TextStyle(
                            fontSize: 12,
                            color: i == path.length ? null : _photoBlue,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: _ui(context, '转到目录'),
          onPressed: _goToFolder,
          icon: const Icon(Icons.drive_file_move_outline, size: 19),
        ),
        IconButton(
          tooltip: _ui(context, '显示隐藏项'),
          isSelected: showHidden,
          onPressed: () {
            showHidden = !showHidden;
            _open(path);
          },
          icon: const Icon(Icons.visibility_off_outlined, size: 18),
          selectedIcon: const Icon(
            Icons.visibility_outlined,
            size: 18,
            color: _photoBlue,
          ),
        ),
        IconButton(
          tooltip: _ui(context, '刷新'),
          onPressed: () => _open(path),
          icon: const Icon(Icons.refresh_rounded, size: 19),
        ),
      ],
    ),
  );

  Widget _folder(String name, {bool sibling = false}) => Tooltip(
    message: name,
    child: InkWell(
      key: ValueKey(sibling ? 'gallery-sibling-$name' : 'gallery-folder-$name'),
      onTap: () => _open([...path.take(path.length - (sibling ? 1 : 0)), name]),
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            Image.asset('assets/macos-icons/folder.png', width: 24, height: 24),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _content() {
    if (images.isNotEmpty) {
      return Column(
        children: [
          Expanded(
            child: ImageBrowserPanel(
              key: ValueKey(album),
              initialImages: images,
              initialIndex: initialIndex,
              startInGrid: startInGrid,
            ),
          ),
          if (loading) const LinearProgressIndicator(minHeight: 2),
          if (error != null)
            Row(
              children: [
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _ui(context, error!),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(onPressed: _load, child: const _UiLabel('重试')),
              ],
            ),
        ],
      );
    }
    if (loading) return const Center(child: CircularProgressIndicator());
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            Icon(
              error == null
                  ? Icons.photo_library_outlined
                  : Icons.cloud_off_outlined,
              size: 36,
              color: muted,
            ),
            const SizedBox(height: 8),
            _UiLabel(
              error == null ? '此目录没有图片' : '无法读取服务器目录',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (error != null) ...[
              Text(
                _ui(context, error!),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12),
              ),
              TextButton(onPressed: _load, child: const _UiLabel('重试')),
            ] else if (folders.isNotEmpty)
              const _UiLabel(
                '选择子目录查看图片',
                style: TextStyle(fontSize: 12, color: muted),
              ),
          ],
        ),
      ),
    );
  }
}
