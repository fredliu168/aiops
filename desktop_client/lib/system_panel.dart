part of 'main.dart';

const _settingsBlue = Color(0xff087af0);

enum _SettingsPage {
  general('通用设置', Icons.settings_rounded, Color(0xff858891)),
  appearance('外观', Icons.desktop_mac_rounded, Color(0xff258aff)),
  mcp('MCP 接入', Icons.link_rounded, Color(0xff00a992)),
  ports('SSH 与端口', Icons.terminal_rounded, Color(0xff41414a)),
  about('关于', Icons.info_outline_rounded, Color(0xff8171dc));

  const _SettingsPage(this.label, this.icon, this.color);
  final String label;
  final IconData icon;
  final Color color;
}

/// Both settings entry points use the same pages. The menu opens Appearance,
/// while the Dock gear still takes the user directly to MCP.
class _SystemPanel extends StatefulWidget {
  const _SystemPanel({
    super.key,
    required this.initial,
    required this.active,
    required this.servers,
    required this.api,
    required this.version,
  });

  final _SettingsPage initial;
  final ServerProfile? active;
  final List<ServerProfile> servers;
  final ServerApi? api;
  final String? version;

  @override
  State<_SystemPanel> createState() => _SystemPanelState();
}

class _SystemPanelState extends State<_SystemPanel> {
  late _SettingsPage page = widget.initial;
  late final visited = {page};
  String? selectedId;

  void select(_SettingsPage next) {
    if (next == page) return;
    setState(() {
      visited.add(next);
      page = next;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final background = dark ? const Color(0xff232326) : const Color(0xfff7f7f9);
    final border = dark ? Colors.white12 : const Color(0x18000000);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(7),
    );
    final buttons = ButtonStyle(
      shape: WidgetStatePropertyAll(shape),
      visualDensity: VisualDensity.standard,
      minimumSize: const WidgetStatePropertyAll(Size(0, 28)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      ),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: WidgetStatePropertyAll(
        theme.textTheme.labelLarge!.copyWith(
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          letterSpacing: 0,
        ),
      ),
    );
    return Theme(
      data: theme.copyWith(
        colorScheme: theme.colorScheme.copyWith(
          primary: dark ? const Color(0xff64adff) : const Color(0xff066bd5),
          onPrimary: dark ? Colors.black : Colors.white,
          onSurface: dark ? const Color(0xfff5f5f7) : const Color(0xff202024),
          onSurfaceVariant: dark
              ? const Color(0xffb8b8c0)
              : const Color(0xff686870),
        ),
        dividerColor: border,
        dividerTheme: DividerThemeData(color: border, thickness: 1, space: 1),
        cardTheme: CardThemeData(
          margin: EdgeInsets.zero,
          color: dark ? const Color(0xff303034) : Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
            side: BorderSide(color: border),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(style: buttons),
        outlinedButtonTheme: OutlinedButtonThemeData(style: buttons),
        textButtonTheme: TextButtonThemeData(style: buttons),
        splashFactory: NoSplash.splashFactory,
      ),
      child: Material(
        color: background,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final compact = bounds.maxWidth < 660;
            final navigation = _SettingsNavigation(
              page: page,
              compact: compact,
              onSelect: select,
              connected: widget.api != null,
            );
            // Keep page state (including an issued key) when resizing across
            // the breakpoint, but don't fetch server details on a local page.
            return Flex(
              direction: compact ? Axis.vertical : Axis.horizontal,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                navigation,
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 850),
                      child: IndexedStack(
                        sizing: StackFit.expand,
                        index: page.index,
                        children: [
                          for (final entry in _SettingsPage.values)
                            if (entry == page ||
                                (visited.contains(entry) &&
                                    (entry == _SettingsPage.mcp ||
                                        entry == _SettingsPage.ports)))
                              ExcludeFocus(
                                excluding: entry != page,
                                child: _content(entry),
                              )
                            else
                              const SizedBox.shrink(),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _content(_SettingsPage entry) => switch (entry) {
    _SettingsPage.general => _GeneralSettings(
      server: widget.active,
      version: widget.version,
      onOpenMcp: () => select(_SettingsPage.mcp),
    ),
    _SettingsPage.appearance => const _AppearanceSettings(),
    _SettingsPage.about => const _AboutContent(),
    _SettingsPage.mcp => _mcp(),
    // Building PortsPanel runs remote commands, so only build it on request.
    _SettingsPage.ports => Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
      child: PortsPanel(api: widget.api!),
    ),
  };

  Widget _mcp() {
    final server =
        widget.active ??
        widget.servers.where((s) => s.id == selectedId).firstOrNull ??
        widget.servers.firstOrNull;
    if (server == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset(
                'assets/macos-icons/servers.png',
                width: 72,
                height: 72,
              ),
              const SizedBox(height: 14),
              const _UiLabel('MCP 接入', style: _settingsHeading),
              const SizedBox(height: 8),
              Text(
                _ui(context, '请先在「我的服务器」添加服务器，再查看 MCP 地址。'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13),
              ),
            ],
          ),
        ),
      );
    }
    String name(ServerProfile s) =>
        s.name.isEmpty ? Uri.parse(s.origin).authority : s.name;
    return SingleChildScrollView(
      key: ValueKey(server.origin),
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: _UiLabel('MCP 接入', style: _settingsHeading),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: widget.api != null
                    ? Text(
                        name(server),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      )
                    : DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: server.id,
                          isExpanded: true,
                          isDense: true,
                          borderRadius: BorderRadius.circular(10),
                          items: [
                            for (final s in widget.servers)
                              DropdownMenuItem(
                                value: s.id,
                                child: Text(
                                  name(s),
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                          ],
                          onChanged: (id) => setState(() => selectedId = id),
                        ),
                      ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: McpAccessDialog._inline(server: server, api: widget.api),
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsNavigation extends StatelessWidget {
  const _SettingsNavigation({
    required this.page,
    required this.compact,
    required this.onSelect,
    required this.connected,
  });

  final _SettingsPage page;
  final bool compact, connected;
  final ValueChanged<_SettingsPage> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final divider = BorderSide(color: theme.dividerColor);
    final secondary = theme.colorScheme.onSurfaceVariant;

    Widget item(_SettingsPage dest) {
      final active = dest == page;
      final enabled = dest != _SettingsPage.ports || connected;
      final label = _ui(context, dest.label);
      final color = active ? Colors.white : theme.colorScheme.onSurface;
      final glyph = Container(
        width: 23,
        height: 23,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color.lerp(dest.color, Colors.white, .22)!, dest.color],
          ),
          border: Border.all(
            color: active ? Colors.white38 : Colors.black12,
            width: .5,
          ),
        ),
        child: Icon(dest.icon, size: 17, color: Colors.white),
      );
      return Semantics(
        key: ValueKey('settings-${dest.name}'),
        selected: active,
        button: true,
        enabled: enabled,
        child: Tooltip(
          message: !enabled
              ? _ui(context, '连接服务器后可查看 SSH 与端口')
              : compact
              ? label
              : '',
          child: Opacity(
            opacity: enabled ? 1 : .52,
            child: Material(
              color: active ? _settingsBlue : Colors.transparent,
              borderRadius: BorderRadius.circular(7),
              child: InkWell(
                borderRadius: BorderRadius.circular(7),
                onTap: enabled ? () => onSelect(dest) : null,
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: compact ? 2 : 8,
                    vertical: 6,
                  ),
                  child: compact
                      ? Center(child: glyph)
                      : Row(
                          children: [
                            glyph,
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                label,
                                style: TextStyle(
                                  color: color,
                                  fontSize: 13,
                                  letterSpacing: 0,
                                ),
                              ),
                            ),
                          ],
                        ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget heading(String title) => Padding(
      padding: const EdgeInsets.fromLTRB(9, 20, 9, 6),
      child: _UiLabel(
        title,
        style: TextStyle(
          color: secondary,
          fontSize: 11,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
    return Container(
      key: ValueKey(compact ? 'settings-tabs' : 'settings-sidebar'),
      width: compact ? null : 198,
      decoration: BoxDecoration(
        color: dark ? const Color(0xff2b2b2f) : const Color(0xffeaeaf0),
        border: compact ? Border(bottom: divider) : Border(right: divider),
      ),
      padding: EdgeInsets.symmetric(horizontal: 11, vertical: compact ? 6 : 0),
      child: compact
          ? Row(
              children: [
                for (final dest in _SettingsPage.values)
                  Expanded(child: item(dest)),
              ],
            )
          : ListView(
              primary: false,
              padding: const EdgeInsets.only(top: 18, bottom: 16),
              children: [
                Row(
                  children: [
                    const SizedBox(width: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.asset(
                        'assets/app_icon.png',
                        width: 39,
                        height: 39,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const _UiLabel(
                            '星巡 AI 智能运维',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          _UiLabel(
                            connected ? '已连接' : '未连接服务器',
                            style: TextStyle(fontSize: 11, color: secondary),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                heading('偏好设置'),
                item(_SettingsPage.general),
                item(_SettingsPage.appearance),
                item(_SettingsPage.about),
                heading('服务器'),
                item(_SettingsPage.mcp),
                item(_SettingsPage.ports),
              ],
            ),
    );
  }
}
