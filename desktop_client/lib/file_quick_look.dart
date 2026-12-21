part of 'main.dart';

bool _quickLookSpace(KeyEvent event) {
  if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.space) {
    return false;
  }
  final keys = HardwareKeyboard.instance;
  final focused = FocusManager.instance.primaryFocus?.context;
  return !keys.isMetaPressed &&
      !keys.isControlPressed &&
      !keys.isAltPressed &&
      !keys.isShiftPressed &&
      focused?.findAncestorWidgetOfExactType<EditableText>() == null;
}

extension _RemoteQuickLook on _FilesPanelState {
  bool _quickLookFiles(KeyEvent event) {
    if (!_quickLookSpace(event) ||
        busy ||
        renaming != null ||
        queryFocus.hasFocus ||
        locationFocus.hasFocus ||
        selected.length != 1 ||
        !isGalleryImage(selected.single)) {
      return false;
    }
    final base = relative;
    if (base == null) return false;
    final images = _serverImages(
      widget.api,
      base,
      sortedRows,
      displayDirectory: home == '/' ? '/$path' : join(home, path),
    );
    final index = images.indexWhere((image) => image.name == selected.single);
    return _showFileQuickLook(context, images, index);
  }
}

extension _LocalQuickLook on _LocalBrowserPanelState {
  Widget _localQuickLook(Widget child) => Focus(
    autofocus: true,
    onKeyEvent: (_, event) {
      if (event is KeyDownEvent &&
          !busy &&
          selected.isNotEmpty &&
          (event.logicalKey == LogicalKeyboardKey.enter ||
              event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
          !HardwareKeyboard.instance.isMetaPressed &&
          !HardwareKeyboard.instance.isControlPressed &&
          !HardwareKeyboard.instance.isAltPressed &&
          !HardwareKeyboard.instance.isShiftPressed) {
        unawaited(_openSelectedText());
        return KeyEventResult.handled;
      }
      if (!_quickLookSpace(event) ||
          loading ||
          uploading ||
          selected.length != 1) {
        return KeyEventResult.ignored;
      }
      final images = [
        for (final entry in entries)
          if (entry.isFile && isGalleryImage(entry.name))
            GalleryImage(
              name: entry.name,
              path: entry.path,
              size: entry.size,
              read: () async {
                if (entry.size > galleryImageLimit) {
                  throw StateError(_imageTooLarge);
                }
                return _readLocalThumbnail(entry);
              },
            ),
      ];
      final index = images.indexWhere((image) => image.path == selected.single);
      return _showFileQuickLook(context, images, index)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    },
    child: Builder(
      builder: (context) => Listener(
        onPointerDown: (_) => Focus.of(context).requestFocus(),
        child: child,
      ),
    ),
  );
}

// 预览只维护窗口内的索引，关闭时由对话框恢复列表焦点和原选择。
bool _showFileQuickLook(
  BuildContext context,
  List<GalleryImage> images,
  int index,
) {
  if (index < 0) return false;
  final loader = _GalleryLoader();

  Widget buildPreview(BuildContext context, StateSetter setState) {
    void step(int delta) =>
        setState(() => index = (index + delta) % images.length);
    final image = images[index];
    final caption = TextStyle(
      fontSize: 12,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        if (event.logicalKey == LogicalKeyboardKey.escape ||
            _quickLookSpace(event)) {
          Navigator.of(context).maybePop();
        } else if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
          step(-1);
        } else if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
          step(1);
        } else {
          return KeyEventResult.ignored;
        }
        return KeyEventResult.handled;
      },
      child: _MacPanelWindow(
        frameKey: const Key('file-quick-look'),
        title: image.name,
        size: const Size(820, 600),
        trailing: SizedBox(
          width: 64,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerRight,
            child: Text('${index + 1} / ${images.length}', style: caption),
          ),
        ),
        child: Column(
          children: [
            Expanded(child: _GalleryPicture(loader, image)),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message: image.path,
                      child: Text(
                        image.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: caption,
                      ),
                    ),
                  ),
                  if (MediaQuery.sizeOf(context).width >= 430)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        _english(context) ? 'Space to close' : '空格关闭',
                        style: caption,
                      ),
                    ),
                  if (images.length > 1)
                    for (final delta in [-1, 1])
                      IconButton(
                        tooltip: _ui(context, delta < 0 ? '上一张' : '下一张'),
                        onPressed: () => step(delta),
                        icon: Icon(
                          delta < 0 ? Icons.chevron_left : Icons.chevron_right,
                          size: 20,
                        ),
                      ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // 侧栏模式的编辑器在根 Overlay 中，会遮挡对话框。
  final hideWindows =
      _desktopOverlayKey.currentState == null &&
      _floatingEditors.isNotEmpty &&
      !_editorsHidden.value;
  if (hideWindows) _editorsHidden.value = true;
  unawaited(
    showMacDialog<void>(
      context: context,
      builder: (_) => StatefulBuilder(builder: buildPreview),
    ).whenComplete(() {
      if (hideWindows) _showFloatingEditors();
    }),
  );
  return true;
}
