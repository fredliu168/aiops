part of 'main.dart';

/// 播放时覆盖整个客户端。退出后按图片返回，即使后续分页改变了排序也能保留选择。
class _ImageSlideshow extends StatefulWidget {
  const _ImageSlideshow({
    required super.key,
    required this.images,
    required this.loader,
    required this.initialIndex,
    required this.interval,
    required this.onInterval,
  });
  final List<GalleryImage> images;
  final _GalleryLoader loader;
  final int initialIndex, interval;
  final ValueChanged<int> onInterval;

  @override
  State<_ImageSlideshow> createState() => _ImageSlideshowState();
}

class _ImageSlideshowState extends State<_ImageSlideshow>
    with WidgetsBindingObserver {
  late List<GalleryImage> images = widget.images;
  late int index = widget.initialIndex;
  late int seconds = widget.interval;
  bool playing = true, ready = false, visible = true;
  Timer? advance, hide;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _showControls();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    advance?.cancel();
    hide?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused) &&
        playing) {
      _toggle();
    }
  }

  // 幻灯片在独立路由里，目录继续加载时保留当前帧和计时进度。
  void updateAlbum(List<GalleryImage> album) {
    final selected = identical(album, images)
        ? index
        : album.indexOf(images[index]);
    if (selected < 0) return;
    setState(() {
      images = album;
      index = selected;
    });
    if (advance == null && ready && playing && images.length > 1) _schedule();
  }

  void _showControls() {
    if (!visible) setState(() => visible = true);
    hide?.cancel();
    if (playing) {
      hide = Timer(
        const Duration(seconds: 3),
        () => setState(() => visible = false),
      );
    }
  }

  void _schedule() {
    advance?.cancel();
    if (!playing || !ready || images.length < 2) return;
    advance = Timer(Duration(seconds: seconds), () => _step(1));
    // 只预取紧邻的一张，避免每次切换都要等网络和解码。
    final next = images[(index + 1) % images.length];
    final loader = widget.loader;
    loader.attach(next);
    unawaited(
      precacheImage(
        _GalleryProvider(loader, next, false),
        context,
        onError: (_, _) {},
      ).whenComplete(() => loader.detach(next)),
    );
  }

  void _step(int delta) {
    if (images.length < 2) return;
    advance?.cancel();
    setState(() {
      ready = false;
      index = (index + delta) % images.length;
    });
  }

  void _toggle() {
    setState(() => playing = !playing);
    _showControls();
    _schedule();
  }

  void _exit() {
    advance?.cancel();
    hide?.cancel();
    Navigator.of(context).pop(images[index]);
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        _exit();
      case LogicalKeyboardKey.space:
        _toggle();
      case LogicalKeyboardKey.arrowLeft:
        _step(-1);
      case LogicalKeyboardKey.arrowRight:
        _step(1);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: ThemeData.dark(),
    child: Material(
      color: Colors.black,
      child: Focus(
        autofocus: true,
        onKeyEvent: _key,
        child: MouseRegion(
          onHover: (_) => _showControls(),
          cursor: visible ? SystemMouseCursors.basic : SystemMouseCursors.none,
          child: Stack(
            key: const Key('gallery-slideshow'),
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggle,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  child: _slide(images[index]),
                ),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: IgnorePointer(
                  ignoring: !visible,
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: ExcludeFocus(child: _controls()),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _slide(GalleryImage image) => _GalleryPicture(
    widget.loader,
    image,
    onReady: () {
      // 淡出的旧图可能晚于新图完成加载。只有当前图的首帧可以启动计时。
      if (images[index] != image) return;
      ready = true;
      _schedule();
    },
  );

  Widget _controls() {
    Widget button(String label, IconData icon, VoidCallback action) =>
        IconButton(
          tooltip: _ui(context, label),
          icon: Icon(icon, size: 22),
          onPressed: action,
          color: Colors.white,
          visualDensity: VisualDensity.compact,
        );
    final multiple = images.length > 1;
    return Padding(
      padding: const EdgeInsets.only(bottom: 26, left: 10, right: 10),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(25),
            color: const Color(0xe028282b),
            border: Border.all(color: Colors.white24, width: .5),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(width: 6),
              Text(
                '${index + 1} / ${images.length}',
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
              const SizedBox(width: 12),
              if (multiple)
                button('上一张', Icons.skip_previous_rounded, () => _step(-1)),
              button(
                playing ? '暂停播放' : '继续播放',
                playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                _toggle,
              ),
              if (multiple) ...[
                button('下一张', Icons.skip_next_rounded, () => _step(1)),
                PopupMenuButton<int>(
                  tooltip: _ui(context, '播放间隔'),
                  initialValue: seconds,
                  color: const Color(0xff303034),
                  onSelected: (value) {
                    setState(() => seconds = value);
                    widget.onInterval(value);
                    _showControls();
                    _schedule();
                  },
                  itemBuilder: (_) => [
                    for (final value in [2, 3, 5, 10])
                      CheckedPopupMenuItem<int>(
                        height: 34,
                        value: value,
                        checked: seconds == value,
                        child: Text('$value ${_ui(context, '秒')}'),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 6,
                    ),
                    child: Row(
                      children: [
                        Text(
                          '$seconds ${_ui(context, '秒')}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        const Icon(Icons.expand_more_rounded, size: 16),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 6),
              button('退出播放', Icons.close_rounded, _exit),
            ],
          ),
        ),
      ),
    );
  }
}
