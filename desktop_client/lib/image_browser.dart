part of 'main.dart';

const _photoBlue = Color(0xff007aff);

/// Dock 的本机图库和文件管理打开的图片窗口共用同一套浏览控件。
class ImageBrowserPanel extends StatefulWidget {
  const ImageBrowserPanel({
    super.key,
    this.initialImages = const [],
    this.initialIndex = 0,
    this.startInGrid = true,
    this.onSelected,
  });

  final List<GalleryImage> initialImages;
  final int initialIndex;
  final bool startInGrid;
  final ValueChanged<int>? onSelected;

  @override
  State<ImageBrowserPanel> createState() => _ImageBrowserPanelState();
}

class _ImageBrowserPanelState extends State<ImageBrowserPanel> {
  late List<GalleryImage> images = widget.initialImages;
  late int index = widget.initialIndex;
  late bool grid = widget.startInGrid;
  final focus = FocusNode(debugLabel: 'gallery');
  final transform = TransformationController();
  final scroll = ScrollController(keepScrollOffset: false);
  late final strip = ScrollController(
    initialScrollOffset: max(0, (widget.initialIndex - 3) * 64.0),
    keepScrollOffset: false,
  );
  var loader = _GalleryLoader();
  bool choosing = false, presenting = false;
  String? error;
  double tileSize = 166;
  int columns = 1;
  double rowExtent = 1;
  Size viewport = Size.zero;
  int seconds = 3;
  bool get standalone => widget.initialImages.isEmpty;
  bool get dark => Theme.of(context).brightness == Brightness.dark;
  Color get canvas => dark ? const Color(0xff1c1c1e) : Colors.white;
  Color get bar => dark ? const Color(0xff29292c) : const Color(0xfff7f7f8);

  @override
  void initState() {
    super.initState();
    if (index > 0) _reveal();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final window = context
        .dependOnInheritedWidgetOfExactType<_DesktopWindowTitleScope>();
    final floating = context
        .dependOnInheritedWidgetOfExactType<_FloatingEditorScope>();
    if ((floating?.active ?? window?.active ?? true) && !presenting) {
      focus.requestFocus();
    }
  }

  @override
  void dispose() {
    focus.dispose();
    transform.dispose();
    scroll.dispose();
    strip.dispose();
    super.dispose();
  }

  Future<void> _open(bool folder) async {
    if (choosing) return;
    setState(() {
      error = null;
      choosing = true;
    });
    try {
      final List<GalleryImage> selection;
      if (folder) {
        final uri = await FilePicker.pickDirectory(
          dialogTitle: _ui(context, '打开文件夹'),
        );
        if (uri == null) return;
        selection = await galleryDirectory(Directory(localPathFrom(uri)));
      } else {
        final picked = await FilePicker.pickFiles(
          dialogTitle: _ui(context, '打开图片'),
          type: FileType.custom,
          allowedExtensions: imageFileExtensions.toList(),
        );
        if (picked.isEmpty) return;
        selection = [
          for (final file in picked)
            if (isGalleryImage(file.name))
              GalleryImage.local(File(file.path ?? localPathFrom(file.uri))),
        ];
      }
      if (!mounted) return;
      if (selection.isEmpty) {
        setState(() => error = _ui(context, '没有找到支持的图片'));
        return;
      }
      loader = _GalleryLoader();
      images = selection;
      _select(0, asGrid: folder || images.length > 1);
    } catch (e) {
      if (mounted) setState(() => error = '${_ui(context, '无法打开图片')} · $e');
    } finally {
      if (mounted) setState(() => choosing = false);
    }
  }

  void _select(int value, {bool? asGrid}) {
    setState(() {
      index = value;
      grid = asGrid ?? grid;
      transform.value = Matrix4.identity();
    });
    widget.onSelected?.call(index);
    _reveal();
  }

  // 延至布局结束，此时能拿到新窗口的列数和实际滚动范围。
  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final controller = grid ? scroll : strip;
      if (!controller.hasClients) return;
      final position = controller.position;
      final start = grid ? (index ~/ columns) * rowExtent + 12 : index * 64.0;
      final end = start + (grid ? rowExtent : 64);
      final view = position.viewportDimension;
      final current = position.pixels;
      if (current <= start && end <= current + view) return;
      controller.jumpTo(
        ((start + end - view) / 2).clamp(0.0, position.maxScrollExtent),
      );
    });
  }

  void _step(int delta) {
    if (images.length > 1) _select((index + delta) % images.length);
  }

  void _scale(double scale) {
    final value = scale.clamp(1.0, 12.0);
    final center = viewport.center(Offset.zero);
    transform.value = Matrix4.diagonal3Values(value, value, 1)
      ..setTranslationRaw(center.dx * (1 - value), center.dy * (1 - value), 0);
  }

  void _zoom(int delta) {
    if (grid) {
      setState(() => tileSize = (tileSize + 32 * delta).clamp(102.0, 294.0));
      _reveal();
    } else {
      _scale(transform.value.getMaxScaleOnAxis() * (delta > 0 ? 1.5 : 1 / 1.5));
    }
  }

  Future<void> _play() async {
    if (presenting || images.isEmpty) return;
    presenting = true;
    // 侧栏模式下文件浮窗直接插在根 Overlay 中，会盖住 Navigator 的新页面。
    // 临时收起这些窗口，结束播放后恢复原有层次与选择。
    final hideWindows =
        _desktopOverlayKey.currentState == null &&
        _floatingEditors.isNotEmpty &&
        !_editorsHidden.value;
    if (hideWindows) _editorsHidden.value = true;
    int? result;
    try {
      result = await Navigator.of(context, rootNavigator: true).push<int>(
        PageRouteBuilder<int>(
          fullscreenDialog: true,
          transitionDuration: const Duration(milliseconds: 180),
          reverseTransitionDuration: const Duration(milliseconds: 150),
          transitionsBuilder: (_, animation, _, child) =>
              FadeTransition(opacity: animation, child: child),
          pageBuilder: (_, _, _) => _ImageSlideshow(
            images: images,
            initialIndex: index,
            loader: loader,
            interval: seconds,
            onInterval: (value) => seconds = value,
          ),
        ),
      );
    } finally {
      presenting = false;
      if (hideWindows) _showFloatingEditors();
    }
    if (!mounted) return;
    _select(result ?? index);
    focus.requestFocus();
  }

  bool escape() {
    if (presenting) return true;
    if (grid || images.length < 2) return false;
    _select(index, asGrid: true);
    return true;
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent ||
        presenting ||
        images.isEmpty ||
        HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        _step(-1);
      case LogicalKeyboardKey.arrowRight:
        _step(1);
      case LogicalKeyboardKey.arrowUp when grid:
        _select(max(0, index - columns));
      case LogicalKeyboardKey.arrowDown when grid:
        _select(min(images.length - 1, index + columns));
      case LogicalKeyboardKey.enter:
        _select(index, asGrid: false);
      case LogicalKeyboardKey.space:
        if (event is KeyDownEvent) _play();
      case LogicalKeyboardKey.escape when standalone:
        escape();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: focus,
    onKeyEvent: _key,
    child: Listener(
      onPointerDown: (_) => focus.requestFocus(),
      child: Material(
        color: canvas,
        child: Column(
          children: [
            if (images.isNotEmpty) _toolbar(),
            if (choosing)
              const LinearProgressIndicator(minHeight: 2, color: _photoBlue),
            if (error != null)
              Container(
                color: const Color(0x18ff9500),
                padding: const EdgeInsets.only(left: 14, right: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        error!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    _button(
                      '关闭提示',
                      Icons.close,
                      () => setState(() => error = null),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: images.isEmpty
                  ? _welcome()
                  : grid
                  ? _grid()
                  : _detail(),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _welcome() => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset(
            'assets/macos-icons/image-viewer.png',
            height: 92,
            width: 92,
          ),
          const SizedBox(height: 6),
          const _UiLabel(
            '浏览本机图片',
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w600,
              letterSpacing: -.5,
            ),
          ),
          const SizedBox(height: 8),
          const _UiLabel(
            '也可在文件管理中双击服务器上的图片',
            style: TextStyle(fontSize: 13, color: muted),
          ),
          const SizedBox(height: 22),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  side: BorderSide(
                    color: Theme.of(context).dividerColor.withValues(alpha: .3),
                  ),
                  minimumSize: const Size(128, 36),
                  foregroundColor: Theme.of(context).colorScheme.onSurface,
                ),
                onPressed: choosing ? null : () => _open(false),
                icon: const Icon(Icons.photo_outlined, size: 17),
                label: const _UiLabel('打开图片'),
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: _photoBlue,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  minimumSize: const Size(128, 36),
                ),
                onPressed: choosing ? null : () => _open(true),
                icon: const Icon(Icons.folder_open_outlined, size: 17),
                label: const _UiLabel('打开文件夹'),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _button(
    String label,
    IconData icon,
    VoidCallback? action, {
    Color? color,
    double size = 19,
  }) => IconButton(
    tooltip: _ui(context, label),
    onPressed: action,
    icon: Icon(icon, size: size),
    color: color,
    style: IconButton.styleFrom(
      fixedSize: const Size.square(32),
      minimumSize: Size.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: EdgeInsets.zero,
    ),
  );

  Widget _toolbar() => Container(
    height: 48,
    padding: const EdgeInsets.symmetric(horizontal: 10),
    decoration: BoxDecoration(
      color: bar,
      border: Border(
        bottom: BorderSide(
          color: Theme.of(context).dividerColor.withValues(alpha: .16),
        ),
      ),
    ),
    child: LayoutBuilder(
      builder: (context, c) {
        final wide = c.maxWidth >= 550;
        Widget segment(String text, IconData icon) => Tooltip(
          message: _ui(context, text),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 16),
                if (wide) ...[
                  const SizedBox(width: 5),
                  _UiLabel(text, style: const TextStyle(fontSize: 12)),
                ],
              ],
            ),
          ),
        );
        return Row(
          children: [
            if (standalone) ...[
              _button(
                '打开图片',
                Icons.add_photo_alternate_outlined,
                choosing ? null : () => _open(false),
              ),
              _button(
                '打开文件夹',
                Icons.folder_open_outlined,
                choosing ? null : () => _open(true),
              ),
              const SizedBox(width: 6),
            ],
            CupertinoSlidingSegmentedControl<bool>(
              groupValue: grid,
              thumbColor: dark ? const Color(0xff5a5a5e) : Colors.white,
              backgroundColor: dark ? Colors.white12 : const Color(0xffe5e5e8),
              children: {
                true: segment('缩略图', Icons.grid_view_rounded),
                false: segment('大图', Icons.crop_original_rounded),
              },
              onValueChanged: (value) {
                if (value != null) _select(index, asGrid: value);
              },
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (standalone && wide)
                      Flexible(
                        child: Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: Text(
                            images[index].name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ),
                    Flexible(
                      child: Text(
                        '${index + 1} / ${images.length}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: dark ? Colors.white70 : Colors.black54,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            _button(
              '缩小',
              Icons.remove_circle_outline_rounded,
              () => _zoom(-1),
              size: 17,
            ),
            if (grid && wide)
              SizedBox(
                width: 95,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    activeTrackColor: _photoBlue,
                    inactiveTrackColor: dark ? Colors.white24 : Colors.black12,
                    thumbColor: Colors.white,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 7,
                      elevation: 2,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 10,
                    ),
                    tickMarkShape: SliderTickMarkShape.noTickMark,
                  ),
                  child: Slider(
                    value: tileSize,
                    min: 102,
                    max: 294,
                    divisions: 6,
                    padding: const EdgeInsets.symmetric(horizontal: 7),
                    onChanged: (value) {
                      setState(() => tileSize = value);
                      _reveal();
                    },
                  ),
                ),
              ),
            if (!grid)
              _button('适合窗口', Icons.fit_screen_outlined, () => _scale(1)),
            _button(
              '放大',
              Icons.add_circle_outline_rounded,
              () => _zoom(1),
              size: 17,
            ),
            const VerticalDivider(width: 14, indent: 14, endIndent: 14),
            _button(
              '播放幻灯片',
              Icons.play_circle_fill_rounded,
              _play,
              color: _photoBlue,
              size: 25,
            ),
          ],
        );
      },
    ),
  );

  Widget _grid() => LayoutBuilder(
    builder: (context, c) {
      final width = max(1.0, c.maxWidth - 24);
      columns = max(1, (width / tileSize).round());
      final height = ((width - 10 * (columns - 1)) / columns) * .76 + 26;
      rowExtent = height + 12;
      return GridView.builder(
        key: const Key('gallery-grid'),
        padding: const EdgeInsets.all(12),
        controller: scroll,
        scrollCacheExtent: const ScrollCacheExtent.pixels(80),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          mainAxisExtent: height,
          mainAxisSpacing: 12,
          crossAxisSpacing: 10,
        ),
        itemCount: images.length,
        itemBuilder: (_, i) => _tile(i, caption: true),
      );
    },
  );

  Widget _tile(int i, {required bool caption}) {
    final image = images[i];
    final selected = index == i;
    return Semantics(
      selected: selected,
      label: image.name,
      button: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey('gallery-tile-$i'),
          behavior: HitTestBehavior.opaque,
          onTap: () => _select(i),
          onDoubleTap: caption ? () => _select(i, asGrid: false) : null,
          child: Column(
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(
                      color: selected ? _photoBlue : Colors.transparent,
                      width: 2.5,
                    ),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: ColoredBox(
                      color: dark ? Colors.white10 : const Color(0xffedeef0),
                      child: _GalleryPicture(loader, image, thumbnail: true),
                    ),
                  ),
                ),
              ),
              if (caption)
                SizedBox(
                  height: 26,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: selected ? _photoBlue : null,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        image.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: selected ? Colors.white : null,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _detail() => LayoutBuilder(
    builder: (context, c) {
      final multiple = images.length > 1;
      return Column(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, area) {
                viewport = area.biggest;
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    GestureDetector(
                      onDoubleTap: () => _scale(
                        transform.value.getMaxScaleOnAxis() > 1 ? 1 : 2,
                      ),
                      child: InteractiveViewer(
                        transformationController: transform,
                        maxScale: 12,
                        minScale: 1,
                        child: _GalleryPicture(loader, images[index]),
                      ),
                    ),
                    if (multiple)
                      for (final prev in [true, false])
                        Align(
                          alignment: prev
                              ? Alignment.centerLeft
                              : Alignment.centerRight,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Material(
                              shape: const CircleBorder(),
                              color: Colors.black45,
                              child: _button(
                                prev ? '上一张' : '下一张',
                                prev
                                    ? Icons.chevron_left_rounded
                                    : Icons.chevron_right_rounded,
                                () => _step(prev ? -1 : 1),
                                color: Colors.white,
                                size: 24,
                              ),
                            ),
                          ),
                        ),
                  ],
                );
              },
            ),
          ),
          if (multiple && c.maxHeight >= 150)
            Container(
              height: c.maxHeight >= 240 ? 72 : 50,
              color: bar,
              alignment: Alignment.center,
              child: SizedBox(
                height: c.maxHeight >= 240 ? 60 : 44,
                width: min(c.maxWidth, images.length * 64.0),
                child: ListView.builder(
                  key: const Key('gallery-strip'),
                  scrollDirection: Axis.horizontal,
                  controller: strip,
                  itemExtent: 64,
                  scrollCacheExtent: const ScrollCacheExtent.pixels(48),
                  itemCount: images.length,
                  itemBuilder: (_, i) => _tile(i, caption: false),
                ),
              ),
            ),
        ],
      );
    },
  );
}
