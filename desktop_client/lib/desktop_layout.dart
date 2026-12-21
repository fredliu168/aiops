part of 'main.dart';

/// Native media windows outlive the file browser that opened them. Keep an
/// entry per window (including identical filenames) until its play call ends.
final _mediaPlayers = ValueNotifier<List<MediaPlayerDockEntry>>(const []);

class MediaPlayerDockEntry {
  MediaPlayerDockEntry._(
    this._name,
    this._onRestore,
    this._onHide,
    this._onClose,
  );

  final String _name;
  final VoidCallback _onRestore, _onHide, _onClose;

  void _restore() {
    if (_mediaPlayers.value.contains(this)) _onRestore();
  }

  void _hide() {
    if (_mediaPlayers.value.contains(this)) _onHide();
  }

  void _quit() {
    if (_mediaPlayers.value.contains(this)) _onClose();
  }

  void dispose() {
    if (!_mediaPlayers.value.contains(this)) return;
    _mediaPlayers.value = [..._mediaPlayers.value]..remove(this);
  }
}

MediaPlayerDockEntry registerMediaPlayer(
  String name, {
  required VoidCallback onRestore,
  required VoidCallback onHide,
  required VoidCallback onClose,
}) {
  final player = MediaPlayerDockEntry._(name, onRestore, onHide, onClose);
  _mediaPlayers.value = [..._mediaPlayers.value, player];
  return player;
}

void _closeMediaPlayers() {
  final players = _mediaPlayers.value;
  if (players.isEmpty) return;
  _mediaPlayers.value = const [];
  for (final player in players) {
    player._onClose();
  }
}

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
      section: 'music',
      title: '音乐播放器',
      icon: Icons.music_note_rounded,
      color: Color(0xffed455f),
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
          '点击日历卡片或顶栏时钟即可打开或恢复日历，查看日期时也能操作其他窗口。\n'
          '拖动 Dock 图标调整顺序，右键可隐藏或退出。拖动标题栏移动窗口，拖动边缘调整大小。点击桌面空白处最小化全部窗口，点击 Dock 图标恢复。\n'
          '单击选中，再单击一次改名。双击或回车打开。${modifier}C 复制到本机，${modifier}V 粘贴上传，Tab 补全路径。\n'
          '从「显示」更换壁纸和切换深浅色。在 Dock 的「系统配置」中可复制 MCP 地址和配置。'
          '\n连接服务器后，打开 Dock 的「浏览器」，用 ${modifier}T 新建标签页，${modifier}L 定位地址栏。',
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
                    item(w.title, () {
                      _desktopWindows.currentState?.focus(w);
                    }),
                  for (final entry in _editorTitles.keys)
                    item(
                      _editorTitles[entry]!,
                      () => _editorActions[entry]?.restore(),
                    ),
                  for (final player in _mediaPlayers.value)
                    item(player._name, player._restore),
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
              _MenuClock(
                onTap: () => _desktopWindows.currentState?.open('calendar'),
              ),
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

  Widget _dockDot(String key, bool open) => Container(
    key: ValueKey(key),
    width: 5,
    height: 5,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      color: open ? Colors.white : Colors.transparent,
      boxShadow: open
          ? const [BoxShadow(color: Colors.black38, blurRadius: 2)]
          : null,
    ),
  );

  Widget _dockContextMenu({
    Key? key,
    required Widget child,
    required VoidCallback hide,
    required VoidCallback quit,
    String? section,
    VoidCallback? open,
  }) => GestureDetector(
    key: key,
    behavior: HitTestBehavior.opaque,
    onSecondaryTapUp: (details) {
      final running = section == null || _openSections.value.contains(section);
      showMacMenu<void>(
        context: context,
        position: details.globalPosition.translate(
          0,
          -details.localPosition.dy - 12,
        ),
        anchor: Alignment.bottomCenter,
        entries: [
          if (!running) ...[
            MacMenuEntry.item(
              '打开',
              icon: Icons.open_in_new_rounded,
              enabled: open != null,
              onSelected: open,
            ),
            const MacMenuEntry.divider(),
          ],
          MacMenuEntry.item(
            '隐藏',
            icon: Icons.visibility_off_outlined,
            enabled: running,
            onSelected: hide,
          ),
          MacMenuEntry.item(
            '退出',
            icon: Icons.close_rounded,
            enabled: running,
            onSelected: quit,
          ),
        ],
      );
    },
    child: child,
  );

  Widget _dockWindow({
    required Key key,
    required String title,
    required Widget icon,
    required String indicator,
    required VoidCallback restore,
    required VoidCallback hide,
    required VoidCallback quit,
    Key? minimizeTarget,
  }) => _dockContextMenu(
    key: key,
    hide: hide,
    quit: quit,
    child: SizedBox(
      width: 66,
      child: Column(
        children: [
          SizedBox.square(
            key: minimizeTarget,
            dimension: 58,
            child: IconButton(
              tooltip: title,
              onPressed: restore,
              icon: icon,
              padding: EdgeInsets.zero,
            ),
          ),
          const SizedBox(height: 1),
          _dockDot(indicator, true),
        ],
      ),
    ),
  );

  // Keep the calendar and newest player visible when pinned apps overflow.
  Widget _dockItems({required Widget apps}) {
    final players = _mediaPlayers.value;
    final calendarOpen = _openSections.value.contains('calendar');
    final remoteOpen = _openSections.value.contains('remote-desktop');
    final showRemote =
        _api != null && (_status?['platform'] == 'macos' || remoteOpen);
    final windows =
        (showRemote ? 1 : 0) +
        _editorTitles.length +
        players.length +
        (calendarOpen ? 1 : 0);
    final width = min(
      (_dockOrder.length + windows) * 66.0 + (players.isEmpty ? 0 : 9),
      MediaQuery.sizeOf(context).width - 32,
    );
    return SizedBox(
      height: 64,
      width: width,
      child: Row(
        children: [
          Expanded(child: apps),
          if (showRemote)
            SizedBox(
              key: _dockTargets['remote-desktop'],
              width: 66,
              child: IconButton(
                key: const ValueKey('dock-remote-desktop'),
                tooltip: _english(context) ? 'Remote desktop' : '远程桌面',
                onPressed: () =>
                    _desktopWindows.currentState?.openRemoteDesktop(
                      directMac: _status?['platform'] == 'macos',
                    ),
                icon: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xff46baff), Color(0xff1456ce)],
                    ),
                  ),
                  child: const Icon(
                    Icons.desktop_mac_rounded,
                    size: 32,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          if (calendarOpen)
            _dockWindow(
              key: const ValueKey('dock-calendar'),
              title: _ui(context, '日历'),
              icon: const _CalendarDockIcon(),
              indicator: 'dock-indicator-calendar',
              restore: () => _desktopWindows.currentState?.open('calendar'),
              hide: () => _desktopWindows.currentState?.hideSection('calendar'),
              quit: () => _desktopWindows.currentState?.quitSection('calendar'),
              minimizeTarget: _dockTargets['calendar'],
            ),
          if (players.isNotEmpty) ...[
            const VerticalDivider(
              width: 9,
              indent: 6,
              endIndent: 9,
              color: Colors.white38,
            ),
            SizedBox(
              width: min(players.length * 66.0, width / 2),
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                reverse: true,
                itemExtent: 66,
                itemCount: players.length,
                itemBuilder: (_, index) {
                  final player = players[players.length - 1 - index];
                  final extension = player._name.split('.').last.toLowerCase();
                  final audio =
                      mediaTypes[extension]?.startsWith('audio/') ?? false;
                  return _dockWindow(
                    key: ObjectKey(player),
                    title: player._name,
                    icon: Image.asset(
                      audio
                          ? 'assets/macos-icons/audio.png'
                          : 'assets/macos-icons/video.png',
                      width: 58,
                      height: 58,
                    ),
                    indicator: 'dock-player-indicator-$index',
                    restore: player._restore,
                    hide: player._hide,
                    quit: player._quit,
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }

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
          child: _dockItems(
            apps: ReorderableListView.builder(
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
                  return _dockWindow(
                    key: ObjectKey(entry),
                    title: _editorTitles[entry]!,
                    icon: Image.asset(
                      _editorIcons[entry] ?? 'assets/macos-icons/text.png',
                      width: 58,
                      height: 58,
                    ),
                    indicator: 'dock-editor-indicator-$index',
                    restore: () => _editorActions[entry]?.restore(),
                    hide: () => _editorActions[entry]?.hide(),
                    quit: () => _editorActions[entry]?.requestClose?.call(),
                    minimizeTarget: GlobalObjectKey(entry),
                  );
                }
                final section = _dockOrder[index];
                final settings = section == 'settings';
                final icon = switch (section) {
                  'music' => 'audio',
                  'settings' => 'system',
                  _ => section,
                };
                final app = _apps.firstWhere(
                  (a) => a.section == section,
                  orElse: () => _apps.last,
                );
                final enabled =
                    settings ||
                    section == 'servers' ||
                    section == 'system' ||
                    section == 'music' ||
                    (section == 'image-viewer' &&
                        _openSections.value.contains(section)) ||
                    _activeServer != null;
                final VoidCallback? open = !enabled
                    ? null
                    : settings
                    ? _openSettings
                    : () => _openSection(section);
                return ReorderableDragStartListener(
                  key: ValueKey('dock-$section'),
                  index: index,
                  child: _dockContextMenu(
                    section: section,
                    open: open,
                    hide: () =>
                        _desktopWindows.currentState?.hideSection(section),
                    quit: () =>
                        _desktopWindows.currentState?.quitSection(section),
                    child: SizedBox(
                      width: 66,
                      child: Column(
                        children: [
                          Tooltip(
                            message: _ui(
                              context,
                              settings ? '系统设置' : app.title,
                            ),
                            child: SizedBox(
                              key: _dockTargets[section],
                              width: 58,
                              height: 58,
                              child: IconButton(
                                style: IconButton.styleFrom(
                                  side: BorderSide.none,
                                  padding: EdgeInsets.zero,
                                  backgroundColor: Colors.transparent,
                                  disabledBackgroundColor: Colors.transparent,
                                ),
                                onPressed: open,
                                icon: Image.asset(
                                  'assets/macos-icons/$icon.png',
                                  width: 58,
                                  height: 58,
                                  errorBuilder: (_, _, _) =>
                                      Icon(app.icon, size: 26),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 1),
                          _dockDot(
                            'dock-indicator-$section',
                            _openSections.value.contains(section),
                          ),
                        ],
                      ),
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
  const _MenuClock({super.key, required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: _ui(context, '打开日历'),
    child: InkWell(
      key: const ValueKey('calendar-clock'),
      onTap: onTap,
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
