part of 'main.dart';

final _desktopOverlayKey = GlobalKey<OverlayState>();

class _DesktopWindow {
  _DesktopWindow(this.id, this.section, this.rect);
  final int id;
  final String section;
  String? pageTitle;
  Rect rect;
  bool minimized = false, maximized = false;
}

class _DesktopWindows extends StatefulWidget {
  const _DesktopWindows({
    super.key,
    required this.section,
    required this.api,
    required this.builder,
  });
  final String section;
  final ServerApi? api;
  final Widget Function(String) builder;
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
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    open(widget.section);
  }

  @override
  void didUpdateWidget(_DesktopWindows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api) {
      windows.removeWhere((w) => w.section != 'servers');
      open(widget.section);
    } else if (oldWidget.section != widget.section) {
      open(widget.section);
    }
  }

  void open(String section, {bool duplicate = false}) {
    setState(() {
      final existing = windows.where((w) => w.section == section).lastOrNull;
      if (existing != null && !duplicate) {
        existing.minimized = false;
        windows.remove(existing);
        windows.add(existing);
      } else {
        final offset = 24.0 + (windows.length % 5) * 28;
        windows.add(
          _DesktopWindow(
            nextId++,
            section,
            Rect.fromLTWH(offset, offset, 980, 620),
          ),
        );
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && windows.isNotEmpty) raise(windows.last);
    });
  }

  /// 点桌面空白处：所有窗口收到最小化，浮层编辑器也一起收起。
  void minimizeAll() {
    final idle = windows.every((w) => w.minimized);
    hideFloatingEditors();
    if (windows.isEmpty || idle) return;
    setState(() {
      for (final window in windows) {
        window.minimized = true;
      }
    });
  }

  /// 把「谁在最前面」同步给浏览器（原生网页视图只在最前面时显示）。
  void _publishFront() {
    final section = windows.isEmpty ? null : windows.last.section;
    if (frontDesktopSection.value != section) {
      frontDesktopSection.value = section;
    }
  }

  void focus(_DesktopWindow window) {
    if (windows.last == window && _activeEditor.value == null) return;
    _activeEditor.value = null;
    raise(window);
    if (windows.last == window) return;
    setState(() {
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
      }
    }
    for (final entry in entries.values) {
      entry.markNeedsBuild();
    }
    _publishFront();
    return Overlay(
      key: _desktopOverlayKey,
      initialEntries: [
        // 最底层是桌面本身：点空白处把所有窗口最小化（窗口盖在它上面，不冲突）。
        OverlayEntry(
          builder: (_) => Builder(
            builder: (context) => GestureDetector(
              key: const ValueKey('desktop-surface'),
              behavior: HitTestBehavior.opaque,
              onTap: minimizeAll,
              // 右键桌面：换壁纸、切亮暗、恢复默认。
              onSecondaryTapUp: (details) =>
                  showMacMenu<String>(
                    context: context,
                    position: details.globalPosition,
                    entries: [
                      MacMenuEntry<String>.item(
                        '更换壁纸…',
                        value: 'wallpaper',
                        icon: Icons.image_outlined,
                      ),
                      MacMenuEntry<String>.item(
                        '恢复默认壁纸',
                        value: 'reset-wallpaper',
                        icon: Icons.wallpaper_outlined,
                      ),
                      MacMenuEntry<String>.divider(),
                      MacMenuEntry<String>.item(
                        '亮色',
                        value: 'light',
                        icon: Icons.light_mode_outlined,
                      ),
                      MacMenuEntry<String>.item(
                        '暗色',
                        value: 'dark',
                        icon: Icons.dark_mode_outlined,
                      ),
                    ],
                  ).then((value) {
                    if (value == null || !context.mounted) return;
                    final app = context.findAncestorStateOfType<_AppState>();
                    switch (value) {
                      case 'wallpaper':
                        app?.chooseWallpaper();
                      case 'reset-wallpaper':
                        app?.resetWallpaper();
                      case 'light':
                        app?.changeAppearance(night: false);
                      case 'dark':
                        app?.changeAppearance(night: true);
                    }
                  }),
              child: const SizedBox.expand(),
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
    final title =
        window.pageTitle ??
        _DesktopLayout._apps
            .firstWhere((a) => a.section == window.section)
            .title;
    // 三个交通灯按钮：鼠标移到这一组上时才显示 × − +（和 macOS 一样）。
    final lights = _TrafficLights(
      dots: [
        _TrafficDot(
          label: _ui(context, '关闭'),
          color: const Color(0xffff6059),
          glyph: '×',
          action: () => setState(() => windows.remove(window)),
        ),
        _TrafficDot(
          label: _ui(context, '最小化'),
          color: const Color(0xffffbd2e),
          glyph: '−',
          action: () => setState(() => window.minimized = true),
        ),
        _TrafficDot(
          label: _ui(context, window.maximized ? '还原窗口' : '最大化'),
          color: const Color(0xff28c840),
          glyph: '+',
          action: () => setState(() => window.maximized = !window.maximized),
        ),
      ],
    );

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

    final content = Container(
      key: ValueKey('desktop-window-${window.id}'),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: windows.last == window
              ? Colors.white.withValues(alpha: .8)
              : Colors.white.withValues(alpha: .35),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: .22),
            blurRadius: 22,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Column(
          children: [
            Container(
              key: ValueKey('window-title-${window.id}'),
              height: 43,
              decoration: BoxDecoration(
                color: Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xff303034)
                    : const Color(0xffefeff0),
                border: const Border(
                  bottom: BorderSide(color: Color(0x14000000)),
                ),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(
                children: [
                  lights,
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      // 双击标题栏切换最大化。
                      onDoubleTap: () =>
                          setState(() => window.maximized = !window.maximized),
                      onPanStart: (_) {
                        focus(window);
                        restoreForDrag();
                      },
                      onPanUpdate: (event) => setState(
                        () => window.rect = fitted(
                          window.rect.shift(event.delta),
                          size,
                        ),
                      ),
                      child: Center(
                        child: Text(
                          _ui(context, title),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color:
                                Theme.of(context).brightness == Brightness.dark
                                ? const Color(0xffceced4)
                                : const Color(0xff58585f),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 72,
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: IconButton(
                        tooltip: _ui(context, '新建窗口'),
                        icon: const Icon(Icons.add, size: 17),
                        onPressed: () => open(window.section, duplicate: true),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Native browser handles its own scrolling and text-selection drags.
            if (window.section == 'browser')
              Expanded(
                child: _DesktopWindowTitleScope(
                  onTitleChanged: (title) {
                    if (!mounted ||
                        !windows.contains(window) ||
                        window.pageTitle == title) {
                      return;
                    }
                    setState(() => window.pageTitle = title);
                  },
                  child: widget.builder(window.section),
                ),
              )
            else
              Expanded(
                child: LayoutBuilder(
                  builder: (_, c) => SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: max(900, c.maxWidth),
                      height: c.maxHeight,
                      child: SingleChildScrollView(
                        child: SizedBox(
                          height: max(500, c.maxHeight),
                          child: _DesktopWindowTitleScope(
                            onTitleChanged: (title) {
                              if (!mounted ||
                                  !windows.contains(window) ||
                                  window.pageTitle == title) {
                                return;
                              }
                              setState(() => window.pageTitle = title);
                            },
                            child: widget.builder(window.section),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    return Positioned(
      key: ValueKey(window.id),
      left: rect.left,
      top: rect.top,
      width: rect.width,
      height: rect.height,
      child: Offstage(
        offstage: window.minimized,
        child: ExcludeFocus(
          excluding: window.minimized || windows.last != window,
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
                          window.rect = Rect.fromLTRB(left, top, right, bottom);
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

/// 一个交通灯按钮的外观与行为。
class _TrafficDot {
  const _TrafficDot({
    required this.label,
    required this.color,
    required this.glyph,
    required this.action,
  });

  final String label;
  final Color color;
  final String glyph;
  final VoidCallback action;
}

/// 窗口左上角的三个交通灯按钮。
///
/// 只在鼠标进入这一组时显示 × − +，移开就隐藏，和 macOS 的观感一致。
class _TrafficLights extends StatefulWidget {
  const _TrafficLights({required this.dots});
  final List<_TrafficDot> dots;
  @override
  State<_TrafficLights> createState() => _TrafficLightsState();
}

class _TrafficLightsState extends State<_TrafficLights> {
  bool hovering = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => hovering = true),
    onExit: (_) => setState(() => hovering = false),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final dot in widget.dots)
          Tooltip(
            message: dot.label,
            child: InkResponse(
              onTap: dot.action,
              radius: 14,
              child: SizedBox(
                width: 24,
                height: 30,
                child: Center(
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: dot.color,
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: hovering
                        ? Text(
                            dot.glyph,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1,
                              fontWeight: FontWeight.w700,
                              color: Colors.black.withValues(alpha: .55),
                            ),
                          )
                        : null,
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

class _DesktopWindowTitleScope extends InheritedWidget {
  const _DesktopWindowTitleScope({
    required this.onTitleChanged,
    required super.child,
  });
  final ValueChanged<String> onTitleChanged;
  @override
  bool updateShouldNotify(_DesktopWindowTitleScope oldWidget) => false;
}
