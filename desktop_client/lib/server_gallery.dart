part of 'main.dart';

/// 从当前连接的工作目录进入，目录和下载均使用相同的相对路径。
class ServerGalleryPanel extends StatefulWidget {
  const ServerGalleryPanel({
    super.key,
    required this.api,
    required this.serverName,
  });

  final ServerApi api;
  final String serverName;

  @override
  State<ServerGalleryPanel> createState() => _ServerGalleryPanelState();
}

class _ServerGalleryPanelState extends State<ServerGalleryPanel> {
  List<String> path = const [];
  List<String> folders = const [];
  List<GalleryImage> images = const [];
  int request = 0;
  bool loading = true;
  bool showHidden = false;
  String? error;

  @override
  void initState() {
    super.initState();
    _open(const []);
  }

  Future<void> _open(List<String> destination) async {
    final id = ++request;
    final dir = destination.join('/');
    setState(() {
      path = destination;
      loading = true;
      error = null;
      folders = const [];
      images = const [];
    });

    void check() {
      if (!mounted || request != id) throw StateError('操作已取消');
    }

    try {
      final entries = await _directoryEntries(
        widget.api,
        dir,
        hideHidden: !showHidden,
        check: check,
      );
      check();
      final children = <String>[];
      for (final row in entries) {
        final name = row['name'];
        if (row['kind'] == 'dir' && name is String && _validFileName(name)) {
          children.add(name);
        }
      }
      int byName(String a, String b) {
        final order = a.toLowerCase().compareTo(b.toLowerCase());
        return order == 0 ? a.compareTo(b) : order;
      }

      final photos = _serverImages(widget.api, dir, entries)
        ..sort((a, b) => byName(a.name, b.name));
      setState(() {
        folders = children..sort(byName);
        images = photos;
        loading = false;
      });
    } catch (e) {
      if (!mounted || request != id) return;
      setState(() {
        loading = false;
        error = e.toString().replaceFirst('Bad state: ', '');
      });
    }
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
                    if (folders.isNotEmpty)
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
                            itemCount: folders.length,
                            itemBuilder: (_, index) => _folder(folders[index]),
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

  Widget _folder(String name) => Tooltip(
    message: name,
    child: InkWell(
      key: ValueKey('gallery-folder-$name'),
      onTap: () => _open([...path, name]),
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
    if (loading) return const Center(child: CircularProgressIndicator());
    if (images.isNotEmpty) {
      return ImageBrowserPanel(key: ObjectKey(images), initialImages: images);
    }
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
                error!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12),
              ),
              TextButton(
                onPressed: () => _open(path),
                child: const _UiLabel('重试'),
              ),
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
