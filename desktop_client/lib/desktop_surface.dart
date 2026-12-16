part of 'main.dart';

enum _DesktopItem {
  servers(Size(104, 100)),
  calendar(DesktopCalendarCard.size);

  const _DesktopItem(this.size);
  final Size size;

  String get preference => 'ui.desktop.position.$name';

  Offset travel(Size area) => Offset(
    max(0, area.width - size.width),
    max(0, area.height - size.height),
  );
}

class _DesktopSurface extends StatefulWidget {
  const _DesktopSurface({
    required this.onBackgroundTap,
    required this.onOpenServers,
  });

  final VoidCallback onBackgroundTap;
  final VoidCallback onOpenServers;

  @override
  State<_DesktopSurface> createState() => _DesktopSurfaceState();
}

class _DesktopSurfaceState extends State<_DesktopSurface> {
  // 按各自可移动的范围保存相对坐标，避免换屏或缩小窗口后图标落到屏幕外。
  final _positions = <_DesktopItem, Offset>{};
  _DesktopItem? _dragging;
  Offset _grab = Offset.zero;
  Offset _preview = Offset.zero;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      for (final item in _DesktopItem.values) {
        final saved = prefs.get(item.preference);
        if (saved is! List || saved.length != 2) continue;
        final x = double.tryParse('${saved.first}');
        final y = double.tryParse('${saved.last}');
        if (x != null && y != null && x >= 0 && x <= 1 && y >= 0 && y <= 1) {
          _positions[item] = Offset(x, y);
        }
      }
    } catch (_) {
      // 偏好设置不可用时仍能打开应用。
    } finally {
      if (mounted) setState(() => _ready = true);
    }
  }

  Future<void> _save(_DesktopItem item, Offset? position) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = position == null
          ? await prefs.remove(item.preference)
          : await prefs.setStringList(item.preference, [
              '${position.dx}',
              '${position.dy}',
            ]);
      if (saved) return;
    } catch (_) {
      // 本次会话继续使用已调整的位置。
    }
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: _UiLabel('无法保存桌面图标位置')));
    }
  }

  void _reset() {
    setState(() {
      _dragging = null;
      _positions.clear();
    });
    for (final item in _DesktopItem.values) {
      unawaited(_save(item, null));
    }
  }

  Offset _origin(_DesktopItem item, Size area) {
    final range = item.travel(area);
    final fraction = _positions[item];
    if (fraction != null) return fraction.scale(range.dx, range.dy);
    return Offset(
      item == _DesktopItem.servers ? min(24, range.dx) : max(0, range.dx - 24),
      min(24, range.dy),
    );
  }

  Offset _clamp(Offset point, Offset range) =>
      Offset(point.dx.clamp(0.0, range.dx), point.dy.clamp(0.0, range.dy));

  // 松手或窗口缩小时，若两个图标重叠，将图标移到最近的可用边上。
  Offset _separate(Offset point, _DesktopItem item, Size area, Rect other) {
    if (!(point & item.size).overlaps(other)) return point;
    final range = item.travel(area);
    final options = [
      Offset(other.left - item.size.width - 8, point.dy),
      Offset(other.right + 8, point.dy),
      Offset(point.dx, other.top - item.size.height - 8),
      Offset(point.dx, other.bottom + 8),
    ];
    var best = point;
    var distance = double.infinity;
    for (final option in options) {
      final candidate = _clamp(option, range);
      final delta = (point - candidate).distanceSquared;
      if (delta < distance && !(candidate & item.size).overlaps(other)) {
        best = candidate;
        distance = delta;
      }
    }
    return best;
  }

  void _drop(_DesktopItem item, Size area, Rect other) {
    final range = item.travel(area);
    final point = _separate(_clamp(_preview, range), item, area, other);
    final previous = _positions[item] ?? Offset.zero;
    final fraction = Offset(
      range.dx == 0 ? previous.dx : point.dx / range.dx,
      range.dy == 0 ? previous.dy : point.dy / range.dy,
    );
    setState(() {
      _dragging = null;
      _positions[item] = fraction;
    });
    unawaited(_save(item, fraction));
  }

  Future<void> _menu(TapUpDetails details) async {
    final value = await showMacMenu<String>(
      context: context,
      position: details.globalPosition,
      entries: const [
        MacMenuEntry.item(
          '更换壁纸…',
          value: 'wallpaper',
          icon: Icons.image_outlined,
        ),
        MacMenuEntry.item(
          '恢复默认壁纸',
          value: 'reset-wallpaper',
          icon: Icons.wallpaper_outlined,
        ),
        MacMenuEntry.item(
          '还原图标位置',
          value: 'reset-icons',
          icon: Icons.grid_view_rounded,
        ),
        MacMenuEntry.divider(),
        MacMenuEntry.item(
          '亮色',
          value: 'light',
          icon: Icons.light_mode_outlined,
        ),
        MacMenuEntry.item('暗色', value: 'dark', icon: Icons.dark_mode_outlined),
      ],
    );
    if (value == null || !mounted) return;
    final app = context.findAncestorStateOfType<_AppState>();
    switch (value) {
      case 'wallpaper':
        app?.chooseWallpaper();
      case 'reset-wallpaper':
        app?.resetWallpaper();
      case 'reset-icons':
        _reset();
      case 'light':
        app?.changeAppearance(night: false);
      case 'dark':
        app?.changeAppearance(night: true);
    }
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: const ValueKey('desktop-surface'),
    behavior: HitTestBehavior.opaque,
    onTap: widget.onBackgroundTap,
    onSecondaryTapUp: _menu,
    child: LayoutBuilder(
      builder: (context, bounds) {
        if (!_ready) return const SizedBox.expand();
        final area = bounds.biggest;
        const server = _DesktopItem.servers;
        const calendar = _DesktopItem.calendar;
        final calendarRect = _origin(calendar, area) & calendar.size;
        final serverRect =
            _separate(_origin(server, area), server, area, calendarRect) &
            server.size;

        Widget icon(_DesktopItem item, Rect rect, Rect other, Widget child) {
          final dragging = item == _dragging;
          final origin = dragging
              ? _clamp(_preview, item.travel(area))
              : rect.topLeft;
          return Positioned(
            key: ValueKey(item),
            left: origin.dx,
            top: origin.dy,
            width: item.size.width,
            height: item.size.height,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onPanStart: (event) => setState(() {
                _dragging = item;
                _grab = event.globalPosition - origin;
                _preview = origin;
              }),
              onPanUpdate: (event) =>
                  setState(() => _preview = event.globalPosition - _grab),
              onPanCancel: () {
                if (_dragging == item) setState(() => _dragging = null);
              },
              onPanEnd: (_) => _drop(item, area, other),
              child: child,
            ),
          );
        }

        final shortcut = icon(server, serverRect, calendarRect, _serverIcon());
        final card = icon(
          calendar,
          calendarRect,
          serverRect,
          _LocalClock(
            dateOnly: true,
            builder: (today) => DesktopCalendarCard(today: today),
          ),
        );
        return Stack(
          children: _dragging == server ? [card, shortcut] : [shortcut, card],
        );
      },
    ),
  );

  Widget _serverIcon() => Material(
    key: const ValueKey('desktop-servers'),
    type: MaterialType.transparency,
    child: InkWell(
      onTap: widget.onOpenServers,
      borderRadius: BorderRadius.circular(12),
      hoverColor: Colors.white.withValues(alpha: .15),
      highlightColor: Colors.white24,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Image.asset('assets/macos-icons/servers.png', width: 76, height: 76),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                _ui(context, '我的服务器'),
                maxLines: 1,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                  fontSize: 12,
                  shadows: [
                    Shadow(
                      color: Colors.black87,
                      blurRadius: 4,
                      offset: Offset(0, 1),
                    ),
                    Shadow(color: Colors.black54, blurRadius: 1),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
