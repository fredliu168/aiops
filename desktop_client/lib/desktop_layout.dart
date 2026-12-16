part of 'main.dart';

extension _DesktopLayout on _DesktopHomeState {
  static const _apps = [
    (
      section: 'servers',
      title: '我的服务器',
      icon: Icons.dns_outlined,
      color: Color(0xff4489ef),
    ),
    (
      section: 'overview',
      title: 'Monitor',
      icon: Icons.dashboard_outlined,
      color: Color(0xff9169db),
    ),
    (
      section: 'playground',
      title: 'Playground',
      icon: Icons.auto_awesome,
      color: Color(0xff6860d6),
    ),
    (
      section: 'nginx',
      title: 'Nginx 配置',
      icon: Icons.settings_ethernet,
      color: Color(0xff37a687),
    ),
    (
      section: 'files',
      title: '文件管理',
      icon: Icons.folder_outlined,
      color: Color(0xff4aace2),
    ),
    (
      section: 'image-viewer',
      title: '图片浏览',
      icon: Icons.photo_library_outlined,
      color: Color(0xff007aff),
    ),
    (
      section: 'shell',
      title: 'Terminal',
      icon: Icons.terminal,
      color: Color(0xff354154),
    ),
    (
      section: 'docker',
      title: '容器与镜像',
      icon: Icons.widgets_outlined,
      color: Color(0xff418ac9),
    ),
    (
      section: 'browser',
      title: '浏览器',
      icon: Icons.public,
      color: Color(0xff2f9be8),
    ),
    (
      section: 'system',
      title: '系统配置',
      icon: Icons.tune,
      color: Color(0xff778393),
    ),
  ];

  Widget _desktopMenuBar() {
    Widget menu(
      String label,
      List<MacMenuEntry<VoidCallback>> Function() entries,
    ) {
      final item = MacMenuButton<VoidCallback>(
        entries: entries,
        onSelected: (action) => action(),
        tooltip: label,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          child: Text(
            label,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
        ),
      );
      return item;
    }

    MacMenuEntry<VoidCallback> item(String label, VoidCallback action) =>
        MacMenuEntry<VoidCallback>.item(label, onSelected: action);
    final app = context.findAncestorStateOfType<_AppState>();
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final modifier = mac ? '⌘' : 'Ctrl+';
    void help() => showMacDialog<void>(
      context: context,
      builder: (_) => MacDialog(
        title: const _UiLabel('使用帮助'),
        content: Text(
          '点击桌面上的「我的服务器」打开服务器列表。拖动服务器图标或日历可调整位置，右键桌面可还原图标位置。\n'
          '拖动 Dock 图标调整顺序。拖动标题栏移动窗口，拖动边缘调整大小。点击桌面空白处最小化全部窗口，点击 Dock 图标恢复。\n'
          '单击选中，再单击一次改名。双击或回车打开。${modifier}C 复制到本机，${modifier}V 粘贴上传，Tab 补全路径。\n'
          '从「显示」更换壁纸和切换深浅色。在 Dock 的「系统配置」中可复制 MCP 地址和配置。'
          '${mac ? '\n在 Dock 的「浏览器」中输入网址即可浏览网页。' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const _UiLabel('完成'),
          ),
        ],
      ),
    );
    return ClipRect(
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: Container(
          height: 32,
          color: Theme.of(context).colorScheme.surface.withValues(alpha: .52),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              _applicationMenu(iconSize: 23),
              menu(_ui(context, '编辑'), () {
                final focused = FocusManager.instance.primaryFocus?.context;
                final copy = focused == null
                    ? null
                    : Actions.handler(focused, CopySelectionTextIntent.copy);
                final paste = focused == null
                    ? null
                    : Actions.handler(
                        focused,
                        const PasteTextIntent(SelectionChangedCause.toolbar),
                      );
                return [
                  MacMenuEntry<VoidCallback>.item(
                    '复制',
                    enabled: copy != null,
                    onSelected: copy,
                  ),
                  MacMenuEntry<VoidCallback>.item(
                    '粘贴',
                    enabled: paste != null,
                    onSelected: paste,
                  ),
                ];
              }),
              menu(
                _ui(context, '显示'),
                () => [
                  item('亮色', () => app?.changeAppearance(night: false)),
                  item('暗色', () => app?.changeAppearance(night: true)),
                  MacMenuEntry.divider(),
                  item('桌面与外观', _openSettings),
                  item('更换壁纸…', chooseWallpaper),
                  item('恢复默认壁纸', resetWallpaper),
                ],
              ),
              menu(
                _ui(context, '窗口'),
                () => [
                  item(
                    '新建窗口',
                    () => _desktopWindows.currentState?.open(
                      _section,
                      duplicate: true,
                    ),
                  ),
                  MacMenuEntry.divider(),
                  for (final w
                      in _desktopWindows.currentState?.windows ??
                          <_DesktopWindow>[])
                    item(_desktopWindowTitle(w.section), () {
                      _desktopWindows.currentState?.focus(w);
                    }),
                  for (final entry in _editorTitles.keys)
                    item(
                      _editorTitles[entry]!,
                      () => _editorRaise[entry]?.call(),
                    ),
                ],
              ),
              menu(_ui(context, '帮助'), () => [item('使用帮助', help)]),
              const Spacer(),
              if (_api != null) _accountButton(),
              IconButton(
                tooltip: _ui(context, '桌面与外观'),
                onPressed: _openSettings,
                icon: const Icon(Icons.tune_rounded, size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 34,
                  height: 30,
                ),
              ),
              const SizedBox(width: 8),
              const _MenuClock(),
            ],
          ),
        ),
      ),
    );
  }

  /// 切换工作区时 didUpdateWidget 会负责打开窗口，避免在同一帧插入两次。
  void _openSection(String section) {
    if (_section == section) {
      _desktopWindows.currentState?.open(section);
      return;
    }
    _updateDesktop(() => _section = section);
  }

  /// 窗口标题：Dock 应用用注册表里的名字，其它（如服务端）用固定名称。
  String _desktopWindowTitle(String section) => _apps
      .firstWhere(
        (a) => a.section == section,
        orElse: () => (
          section: section,
          title: section == 'servers' ? '我的服务器' : section,
          icon: Icons.dns_outlined,
          color: brandBlue,
        ),
      )
      .title;

  Widget _desktopDock() => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: ClipRRect(
      borderRadius: BorderRadius.circular(23),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: Theme.of(context).brightness == Brightness.dark
                  ? const [Color(0x88232329), Color(0x661e1f27)]
                  : const [Color(0x66edf1ff), Color(0x36dddfe8)],
            ),
            borderRadius: BorderRadius.circular(23),
            border: Border.all(color: Colors.white.withValues(alpha: .5)),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: SizedBox(
            height: 64,
            width: min(
              (_dockOrder.length + _editorTitles.length) * 66.0,
              MediaQuery.sizeOf(context).width - 32,
            ),
            child: ReorderableListView.builder(
              scrollDirection: Axis.horizontal,
              buildDefaultDragHandles: false,
              onReorderItem: (a, b) {
                if (a < _dockOrder.length && b < _dockOrder.length) {
                  _reorderDock(a, b);
                }
              },
              itemCount: _dockOrder.length + _editorTitles.length,
              proxyDecorator: (child, index, animation) =>
                  Material(color: Colors.transparent, child: child),
              itemBuilder: (_, index) {
                if (index >= _dockOrder.length) {
                  final entry = _editorTitles.keys.elementAt(
                    index - _dockOrder.length,
                  );
                  return SizedBox(
                    key: ObjectKey(entry),
                    width: 66,
                    child: Column(
                      children: [
                        SizedBox(
                          width: 58,
                          height: 58,
                          child: IconButton(
                            tooltip: _editorTitles[entry],
                            onPressed: () => _editorRaise[entry]?.call(),
                            icon: Image.asset(
                              _editorIcons[entry] ??
                                  'assets/macos-icons/text.png',
                              width: 58,
                              height: 58,
                            ),
                            padding: EdgeInsets.zero,
                          ),
                        ),
                        const SizedBox(height: 2),
                        const Icon(Icons.circle, size: 4),
                      ],
                    ),
                  );
                }
                final section = _dockOrder[index];
                final settings = section == 'settings';
                final app = _apps.firstWhere(
                  (a) => a.section == section,
                  orElse: () => _apps.last,
                );
                final enabled =
                    settings ||
                    section == 'servers' ||
                    section == 'image-viewer' ||
                    section == 'system' ||
                    _activeServer != null;
                return ReorderableDragStartListener(
                  key: ValueKey('dock-$section'),
                  index: index,
                  child: SizedBox(
                    width: 66,
                    child: Column(
                      children: [
                        Tooltip(
                          message: _ui(context, settings ? '系统设置' : app.title),
                          child: SizedBox(
                            width: 58,
                            height: 58,
                            child: IconButton(
                              style: IconButton.styleFrom(
                                side: BorderSide.none,
                                padding: EdgeInsets.zero,
                                backgroundColor: Colors.transparent,
                                disabledBackgroundColor: Colors.transparent,
                              ),
                              onPressed: !enabled
                                  ? null
                                  : settings
                                  ? _openSettings
                                  : () => _openSection(section),
                              icon: Image.asset(
                                'assets/macos-icons/${settings ? 'system' : section}.png',
                                width: 58,
                                height: 58,
                                errorBuilder: (_, _, _) =>
                                    Icon(app.icon, size: 26),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 2),
                        ValueListenableBuilder<String?>(
                          valueListenable: frontDesktopSection,
                          builder: (context, front, _) => Container(
                            key: ValueKey('dock-indicator-$section'),
                            width: 4,
                            height: 4,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: front == section
                                  ? Theme.of(context).colorScheme.onSurface
                                  : Colors.transparent,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    ),
  );
}

const _wallpapers = {
  'golden': '金门大桥日落',
  'sonoma': 'Sonoma',
  'dusk': '暮色山丘',
  'neopanic': '霞光山峦',
};
const _defaultWallpaper = 'neopanic';

class _DesktopWallpaper extends StatelessWidget {
  const _DesktopWallpaper({this.path});
  final String? path;

  @override
  Widget build(BuildContext context) {
    final choice = path ?? _defaultWallpaper;
    if (_wallpapers.containsKey(choice)) return _WallpaperArt(preset: choice);
    const fallback = _WallpaperArt(preset: _defaultWallpaper);
    if (choice.isEmpty || !File(choice).existsSync()) return fallback;
    return Image.file(
      File(choice),
      key: const ValueKey('custom-wallpaper'),
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      errorBuilder: (_, _, _) => fallback,
    );
  }
}

/// 测试用：把桌面壁纸单独拿出来渲染（_DesktopWallpaper 是私有的）。
class DesktopWallpaperForTest extends StatelessWidget {
  const DesktopWallpaperForTest({super.key, this.path});
  final String? path;
  @override
  Widget build(BuildContext context) => _DesktopWallpaper(path: path);
}

/// Refresh just the time-sensitive widgets, including after sleep.
class _LocalClock extends StatefulWidget {
  const _LocalClock({required this.builder, this.dateOnly = false});
  final Widget Function(DateTime) builder;
  final bool dateOnly;
  @override
  State<_LocalClock> createState() => _LocalClockState();
}

class _LocalClockState extends State<_LocalClock> with WidgetsBindingObserver {
  DateTime now = DateTime.now();
  Timer? timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _schedule();
  }

  void _schedule() {
    timer?.cancel();
    final next = widget.dateOnly
        ? DateTime(now.year, now.month, now.day + 1).difference(now)
        : Duration(milliseconds: 60000 - now.millisecondsSinceEpoch % 60000);
    timer = Timer(next, _refresh);
  }

  void _refresh() {
    setState(() => now = DateTime.now());
    _schedule();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  @override
  void dispose() {
    timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(widget.dateOnly ? DateUtils.dateOnly(now) : now);
}

class _MenuClock extends StatelessWidget {
  const _MenuClock();

  @override
  Widget build(BuildContext context) => Tooltip(
    message: _ui(context, '打开日历'),
    child: InkWell(
      key: const ValueKey('calendar-clock'),
      onTap: () => _openCalendar(context),
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: _LocalClock(builder: (now) => _label(context, now)),
      ),
    ),
  );

  Widget _label(BuildContext context, DateTime now) {
    final en = _english(context);
    final date = en
        ? '${const ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'][now.weekday - 1]}, ${now.month}/${now.day}'
        : '${now.month}月${now.day}日周${'一二三四五六日'[now.weekday - 1]}';
    final time =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    return Text(
      '$date $time',
      style: const TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
        fontFeatures: [ui.FontFeature.tabularFigures()],
      ),
    );
  }
}
