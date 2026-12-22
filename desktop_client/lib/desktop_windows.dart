part of 'main.dart';

final _desktopOverlayKey = GlobalKey<OverlayState>();

class _DesktopWindow {
  _DesktopWindow(this.id, this.section, Rect rect)
    : geometry = ValueNotifier(rect);
  final String id;
  final String section;
  DesktopProtocol? direct;
  late final remoteViewport = GlobalKey<_DesktopViewportState>();
  GalleryAlbum? gallery;
  String? pageTitle;
  final ValueNotifier<Rect> geometry;
  Rect get rect => geometry.value;
  set rect(Rect value) => geometry.value = value;
  bool minimized = false, maximized = false;
  bool hiddenByDock = false;
  bool get visible => !minimized && !hiddenByDock;

  bool get isCalendar => section == 'calendar';
  String get title => section == 'remote-desktop'
      ? '远程桌面'
      : isCalendar
      ? '日历'
      : _DesktopLayout._apps.firstWhere((a) => a.section == section).title;
}

class _DesktopWindows extends StatefulWidget {
  const _DesktopWindows({
    super.key,
    required this.section,
    required this.api,
    required this.builder,
    required this.onOpenServers,
    required this.onQuitMusic,
    required this.openSections,
  });
  final String section;
  final ServerApi? api;
  final Widget Function(_DesktopWindow) builder;
  final VoidCallback onOpenServers;
  final VoidCallback onQuitMusic;
  final ValueNotifier<Set<String>> openSections;
  @override
  State<_DesktopWindows> createState() => _DesktopWindowsState();
}

class _DesktopWindowsState extends State<_DesktopWindows> {
  final windows = <_DesktopWindow>[];
  final entries = <_DesktopWindow, OverlayEntry>{};
  int nextId = 0;
  OverlayEntry entryFor(_DesktopWindow window) => entries.putIfAbsent(
    window,
    () => OverlayEntry(
      builder: (_) => LayoutBuilder(
        builder: (_, c) => Stack(children: [buildWindow(window, c.biggest)]),
      ),
    ),
  );
  void raise(_DesktopWindow window) {
    final overlay = _desktopOverlayKey.currentState;
    final entry = entryFor(window);
    if (overlay != null) {
      if (!entry.mounted) overlay.insert(entry);
      overlay.rearrange([entry], below: entry);
    }
  }

  @override
  void dispose() {
    for (final entry in entries.values) {
      entry.remove();
      entry.dispose();
    }
    for (final window in windows) {
      window.geometry.dispose();
    }
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // 初次进入桌面时由用户点击图标打开服务器列表。
    if (widget.section != 'servers') open(widget.section);
  }

  @override
  void didUpdateWidget(_DesktopWindows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api) {
      windows.removeWhere((w) => w.section != 'servers' && !w.isCalendar);
      open(widget.section);
    } else if (oldWidget.section != widget.section) {
      open(widget.section);
    }
  }

  void hideSection(String section) {
    setState(() {
      for (final window in windows) {
        if (window.section == section && window.visible) {
          window.hiddenByDock = true;
        }
      }
    });
  }

  void quitSection(String section) {
    if (section == 'music') widget.onQuitMusic();
    setState(() => windows.removeWhere((w) => w.section == section));
  }

  // Hide is an app-wide action. Leave separately minimized windows alone.
  List<_DesktopWindow> _unhide(String section) {
    final group = windows
        .where((w) => w.section == section && w.hiddenByDock)
        .toList();
    if (group.isEmpty) return group;
    windows.removeWhere((w) => w.section == section && w.hiddenByDock);
    for (final window in group) {
      window.hiddenByDock = false;
    }
    windows.addAll(group);
    return group;
  }

  void openRemoteDesktop({DesktopProtocol? direct}) {
    final existing = windows.any((w) => w.section == 'remote-desktop');
    open('remote-desktop');
    if (!existing) windows.last.direct = direct;
  }

  void open(String section, {bool duplicate = false, GalleryAlbum? gallery}) {
    _activeEditor.value = null;
    final restored = _unhide(section);
    setState(() {
      final existing = windows.where((w) => w.section == section).lastOrNull;
      if (existing != null &&
          (!duplicate ||
              existing.isCalendar ||
              section == 'music' ||
              section == 'remote-desktop')) {
        existing.minimized = false;
        windows.remove(existing);
        windows.add(existing);
      } else if (section == 'calendar') {
        // 日历由时钟和桌面卡片共用，不切换当前工作区。
        final area = context.size!;
        windows.add(
          _DesktopWindow(
            'calendar',
            section,
            Rect.fromCenter(
              center: area.center(Offset.zero),
              width: _calendarSize.width,
              height: _calendarSize.height,
            ),
          ),
        );
      } else {
        final offset = 24.0 + (windows.length % 5) * 28;
        windows.add(
          _DesktopWindow(
            (nextId++).toString(),
            section,
            section == 'music'
                ? Rect.fromLTWH(offset, offset, 836, 604)
                : Rect.fromLTWH(offset, offset, 980, 620),
          ),
        );
      }
      // 只在打开新内容时替换相册。点击 Dock 恢复时保留当前目录和选择。
      if (gallery != null) windows.last.gallery = gallery;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || windows.isEmpty) return;
      for (final window in restored) {
        if (window != windows.last && windows.contains(window)) raise(window);
      }
      raise(windows.last);
    });
  }

  /// 点桌面空白处：所有窗口收到最小化，浮层编辑器也一起收起。
  void minimizeAll() {
    final idle = windows.every((w) => !w.visible);
    hideFloatingEditors();
    if (windows.isEmpty || idle) return;
    setState(() {
      for (final window in windows) {
        if (window.visible) window.minimized = true;
      }
    });
  }

  // 键盘焦点跟随最前面的可见窗口。
  _DesktopWindow? get front =>
      windows.reversed.where((w) => w.visible).firstOrNull;

  // Dock 显示所有已打开的应用，包括后台和最小化的窗口。
  void _publishWindows() {
    final section = front?.section;
    final open = windows.map((w) => w.section).toSet();
    final changed = !setEquals(open, widget.openSections.value);
    if (!changed && frontDesktopSection.value == section) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      frontDesktopSection.value = section;
      if (changed) widget.openSections.value = open;
    });
  }

  void focus(_DesktopWindow window) {
    if (!windows.contains(window)) return;
    if (window.visible &&
        windows.last == window &&
        _activeEditor.value == null) {
      return;
    }
    _activeEditor.value = null;
    for (final restored in _unhide(window.section)) {
      if (restored != window) raise(restored);
    }
    raise(window);
    setState(() {
      window.minimized = false;
      windows.remove(window);
      windows.add(window);
    });
  }

  Rect fitted(Rect r, Size size) {
    final width = r.width.clamp(min(420.0, size.width), size.width).toDouble();
    final height = r.height
        .clamp(min(280.0, size.height), size.height)
        .toDouble();
    return Rect.fromLTWH(
      r.left.clamp(0.0, max(0.0, size.width - width)),
      r.top.clamp(0.0, max(0.0, size.height - height)),
      width,
      height,
    );
  }

  @override
  Widget build(BuildContext context) {
    for (final window in entries.keys.toList()) {
      if (!windows.contains(window)) {
        final entry = entries.remove(window)!;
        entry.remove();
        entry.dispose();
        window.geometry.dispose();
      }
    }
    for (final entry in entries.values) {
      entry.markNeedsBuild();
    }
    _publishWindows();
    return Overlay(
      key: _desktopOverlayKey,
      // 收起中的窗口可以绘制到 Dock 后方，避免在工作区边界被截断。
      clipBehavior: Clip.none,
      initialEntries: [
        OverlayEntry(
          builder: (_) => Positioned.fill(
            child: _DesktopSurface(
              onBackgroundTap: minimizeAll,
              onOpenServers: () => widget.onOpenServers(),
            ),
          ),
        ),
        for (final window in windows) entryFor(window),
      ],
    );
  }

  Widget buildWindow(_DesktopWindow window, Size size) {
    final rect = window.maximized
        ? Offset.zero & size
        : fitted(window.rect, size);
    final title = window.pageTitle ?? window.title;
    final active = window == front;
    final desktop = window.section == 'remote-desktop'
        ? widget.api!.portMappings.desktop
        : null;
    final compactSpeed = rect.width < 640;

    /// 最大化状态下开始拖动：先还原成普通窗口。
    ///
    /// [keepGeometry] 为 true 时以当前铺满的几何作为基准（拖边缘缩放要跟着指针走），
    /// 为 false 时回到最大化之前记住的大小（拖标题栏移动不该突然铺满）。
    void restoreForDrag({bool keepGeometry = false}) {
      if (!window.maximized) return;
      setState(() {
        if (keepGeometry) window.rect = Offset.zero & size;
        window.maximized = false;
      });
    }

    final panel = _DesktopWindowTitleScope(
      active: active,
      onTitleChanged: (title) {
        if (!mounted ||
            !windows.contains(window) ||
            window.pageTitle == title) {
          return;
        }
        setState(() => window.pageTitle = title);
      },
      child: window.isCalendar ? _calendarContent() : widget.builder(window),
    );
    final content = _MacWindowFrame(
      key: window.isCalendar
          ? _calendarKey
          : ValueKey('desktop-window-${window.id}'),
      titleKey: ValueKey('window-title-${window.id}'),
      titleInset: desktop == null ? 80 : (compactSpeed ? 164 : 246),
      title: Text(_ui(context, title)),
      leadingAccessory: desktop == null
          ? null
          : ListenableBuilder(
              listenable: desktop,
              builder: (_, _) {
                final traffic = desktop.traffic;
                if (traffic == null) return const SizedBox.shrink();
                return Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: DesktopNetworkSpeed(traffic, compact: compactSpeed),
                );
              },
            ),
      unifiedToolbar: window.section == 'files' && widget.api != null,
      // The macOS compositor excludes foreground paint bounds from native
      // hit testing. A rounded border spans the entire embedded WebKit view.
      borderOnForeground: window.section != 'browser',
      active: active,
      zoomed: window.maximized,
      onClose: () {
        if (window.section == 'music') widget.onQuitMusic();
        setState(() => windows.remove(window));
      },
      onMinimize: () => setState(() => window.minimized = true),
      onZoom: () => setState(() => window.maximized = !window.maximized),
      onMoveStart: () {
        focus(window);
        restoreForDrag();
      },
      // Position changes bypass the workspace and panel builders.
      onMove: (delta) {
        window.rect = fitted(window.rect.shift(delta), size);
      },
      trailing: desktop != null
          ? ListenableBuilder(
              listenable: desktop,
              builder: (context, _) => desktop.connected
                  ? _desktopControls(
                      desktop,
                      full: false,
                      toggle: () =>
                          window.remoteViewport.currentState?.toggle(),
                      exit: () => quitSection('remote-desktop'),
                    )
                  : const SizedBox.shrink(),
            )
          : window.isCalendar ||
                window.section == 'music' ||
                (window.section == 'image-viewer' && widget.api == null)
          ? null
          : IconButton(
              tooltip: _ui(context, '新建窗口'),
              icon: Icon(switch (window.section) {
                'browser' => Icons.open_in_new_rounded,
                'files' => Icons.add_to_photos_outlined,
                _ => Icons.add,
              }, size: 17),
              onPressed: () => open(window.section, duplicate: true),
            ),
      // These panels adapt to the window and own their scroll gestures.
      child:
          const {
            'browser',
            'calendar',
            'docker',
            'files',
            'image-viewer',
            'music',
            'nginx',
            'overview',
            'playground',
            'remote-desktop',
          }.contains(window.section)
          ? panel
          : LayoutBuilder(
              builder: (_, c) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: max(900, c.maxWidth),
                  height: c.maxHeight,
                  child: SingleChildScrollView(
                    child: SizedBox(
                      height: max(500, c.maxHeight),
                      child: panel,
                    ),
                  ),
                ),
              ),
            ),
    );
    return ValueListenableBuilder<Rect>(
      key: ValueKey(window.id),
      valueListenable: window.geometry,
      builder: (_, position, child) {
        final bounds = window.maximized
            ? Offset.zero & size
            : fitted(position, size);
        return Positioned.fromRect(rect: bounds, child: child!);
      },
      // Keep the same child during movement so panels are neither rebuilt nor
      // repainted for each pointer event. Resizing still rebuilds their layout.
      child: RepaintBoundary(
        child: _WindowMinimize(
          minimized: !window.visible,
          target: _dockTargets[window.section]!,
          child: ExcludeFocus(
            excluding: !active,
            child: Listener(
              onPointerDown: (_) => focus(window),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  content,
                  for (final edge in const [
                    Alignment.topLeft,
                    Alignment.topCenter,
                    Alignment.topRight,
                    Alignment.centerLeft,
                    Alignment.centerRight,
                    Alignment.bottomLeft,
                    Alignment.bottomCenter,
                    Alignment.bottomRight,
                  ])
                    Align(
                      alignment: edge,
                      child: MouseRegion(
                        hitTestBehavior: HitTestBehavior.opaque,
                        cursor: edge.x == 0
                            ? SystemMouseCursors.resizeUpDown
                            : edge.y == 0
                            ? SystemMouseCursors.resizeLeftRight
                            : edge.x == edge.y
                            ? const _DiagonalResizeCursor(false)
                            : const _DiagonalResizeCursor(true),
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanStart: (_) {
                            focus(window);
                            restoreForDrag(keepGeometry: true);
                          },
                          onPanUpdate: (event) => setState(() {
                            final rect = window.maximized
                                ? Offset.zero & size
                                : fitted(window.rect, size);
                            var left = rect.left,
                                top = rect.top,
                                right = rect.right,
                                bottom = rect.bottom;
                            if (edge.x < 0) {
                              left = (left + event.delta.dx).clamp(
                                0.0,
                                right - min(420.0, size.width),
                              );
                            }
                            if (edge.x > 0) {
                              right = (right + event.delta.dx).clamp(
                                left + min(420.0, size.width),
                                size.width,
                              );
                            }
                            if (edge.y < 0) {
                              top = (top + event.delta.dy).clamp(
                                0.0,
                                bottom - min(280.0, size.height),
                              );
                            }
                            if (edge.y > 0) {
                              bottom = (bottom + event.delta.dy).clamp(
                                top + min(280.0, size.height),
                                size.height,
                              );
                            }
                            window.rect = Rect.fromLTRB(
                              left,
                              top,
                              right,
                              bottom,
                            );
                          }),
                          child: SizedBox(
                            key: ValueKey(
                              'resize-${window.id}-${edge.x}-${edge.y}',
                            ),
                            width: edge.x == 0
                                ? max(0, rect.width - 36)
                                : edge.y == 0
                                ? 7
                                : 18,
                            height: edge.y == 0
                                ? max(0, rect.height - 36)
                                : edge.x == 0
                                ? 7
                                : 18,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// A native session supplies diagonal cursors on macOS versions where Flutter's
// standard diagonal cursor names fall back to the arrow.
class _DiagonalResizeCursor extends MouseCursor {
  const _DiagonalResizeCursor(this.reverse);
  final bool reverse;
  @override
  String get debugDescription => 'desktop-diagonal-$reverse';
  @override
  MouseCursorSession createSession(int device) =>
      _DiagonalResizeSession(this, device);
  @override
  bool operator ==(Object other) =>
      other is _DiagonalResizeCursor && reverse == other.reverse;
  @override
  int get hashCode => reverse.hashCode;
}

class _DiagonalResizeSession extends MouseCursorSession {
  _DiagonalResizeSession(_DiagonalResizeCursor super.cursor, super.device);
  @override
  Future<void> activate() async {
    final reverse = (cursor as _DiagonalResizeCursor).reverse;
    final fallback = reverse
        ? SystemMouseCursors.resizeUpRightDownLeft
        : SystemMouseCursors.resizeUpLeftDownRight;
    if (!Platform.isMacOS) {
      await const MethodChannel('flutter/mousecursor').invokeMethod<void>(
        'activateSystemCursor',
        {'device': device, 'kind': fallback.kind},
      );
      return;
    }
    try {
      await const MethodChannel('xingxun/cursor')
          .invokeMethod<void>('diagonal', reverse);
    } catch (_) {
      await const MethodChannel('flutter/mousecursor').invokeMethod<void>(
        'activateSystemCursor',
        {'device': device, 'kind': fallback.kind},
      );
    }
  }

  @override
  void dispose() {}
}

class _DesktopWindowTitleScope extends InheritedWidget {
  const _DesktopWindowTitleScope({
    required this.active,
    required this.onTitleChanged,
    required super.child,
  });
  final ValueChanged<String> onTitleChanged;
  final bool active;
  @override
  bool updateShouldNotify(_DesktopWindowTitleScope oldWidget) =>
      active != oldWidget.active;
}
