part of 'main.dart';

const _settingsBlue = Color(0xff087af0);

enum _SettingsPage {
  general('通用设置', Icons.settings_rounded, Color(0xff858891)),
  appearance('外观', Icons.desktop_mac_rounded, Color(0xff258aff)),
  mcp('MCP 接入', Icons.link_rounded, Color(0xff00a992)),
  cinema('影院协同', Icons.movie_filter_rounded, Color(0xffd9741c)),
  lan('异地组网', Icons.hub_rounded, Color(0xff05877b)),
  ports('SSH 与端口', Icons.terminal_rounded, Color(0xff41414a)),
  linuxNetwork('Linux 网络', Icons.settings_ethernet_rounded, Color(0xff3975bd)),
  mappings('端口映射', Icons.swap_horiz_rounded, Color(0xff087af0)),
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
    required this.localMcp,
    required this.onLanSsh,
    required this.active,
    required this.servers,
    required this.api,
    required this.version,
  });

  final _SettingsPage initial;
  final _LocalMcpController localMcp;
  final ValueChanged<String> onLanSsh;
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
                                        entry == _SettingsPage.cinema ||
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
    _SettingsPage.cinema => _CinemaSettings(api: widget.api),
    _SettingsPage.lan => _LanPanel(onSsh: widget.onLanSsh),
    _SettingsPage.mappings => _MappingPage(
      widget.api!.portMappings,
      key: ObjectKey(widget.api),
    ),
    // Building PortsPanel runs remote commands, so only build it on request.
    _SettingsPage.ports => Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
      child: PortsPanel(api: widget.api!),
    ),
    _SettingsPage.linuxNetwork => _LinuxNetworkSettings(api: widget.api),
  };

  late bool local =
      widget.api is _SshWorkspace ||
      widget.servers.isEmpty && widget.active == null;
  late bool localVisited = local;

  Widget _mcp() {
    final en = _english(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
          child: Align(
            alignment: Alignment.centerLeft,
            child: _SettingsSegments<bool>(
              choices: {
                true: en ? 'Local SSH' : '本地 SSH',
                false: en ? 'Xingxun Server' : '星巡服务端',
              },
              value: local,
              onChanged: (value) => setState(() {
                local = value;
                if (value) localVisited = true;
              }),
            ),
          ),
        ),
        Expanded(
          child: IndexedStack(
            sizing: StackFit.expand,
            index: local ? 0 : 1,
            children: [
              if (localVisited)
                ExcludeFocus(
                  excluding: !local,
                  child: _LocalMcpPanel(widget.localMcp),
                )
              else
                const SizedBox.shrink(),
              ExcludeFocus(excluding: local, child: _remoteMcp()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _remoteMcp() {
    final ssh = widget.api is _SshWorkspace;
    final api = ssh ? null : widget.api;
    final server =
        (ssh ? null : widget.active) ??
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
                child: api != null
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
              child: McpAccessDialog._inline(server: server, api: api),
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
      final enabled =
          connected ||
          (dest != _SettingsPage.ports &&
              dest != _SettingsPage.mappings &&
              dest != _SettingsPage.linuxNetwork);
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
              ? _ui(
                  context,
                  dest == _SettingsPage.mappings
                      ? '连接服务器后可查看端口映射'
                      : dest == _SettingsPage.linuxNetwork
                      ? '连接服务器后可设置 Linux 网络'
                      : '连接服务器后可查看 SSH 与端口',
                )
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
                item(_SettingsPage.lan),
                item(_SettingsPage.about),
                heading('服务器'),
                item(_SettingsPage.mcp),
                item(_SettingsPage.cinema),
                item(_SettingsPage.ports),
                item(_SettingsPage.linuxNetwork),
                item(_SettingsPage.mappings),
              ],
            ),
    );
  }
}

/// 影院协同：选择 / 创建观影档案，让这台 Mac 的播放进度与 Apple TV、iPhone 共享。
/// 档案令牌按服务器 origin 保存到系统钥匙串；PIN 只在解锁请求里使用。
class _CinemaSettings extends StatefulWidget {
  const _CinemaSettings({required this.api});

  final ServerApi? api;

  @override
  State<_CinemaSettings> createState() => _CinemaSettingsState();
}

class _CinemaSettingsState extends State<_CinemaSettings> {
  static const _store = CinemaStore();

  final _name = TextEditingController();
  final _pin = TextEditingController();
  final _newPin = TextEditingController();

  List<CinemaProfile> _profiles = const [];
  CinemaCredential? _credential;
  String? _selectedId;
  String? _error, _authError, _notice;
  bool _loading = false, _busy = false, _unsupported = false, _creating = false;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  @override
  void didUpdateWidget(covariant _CinemaSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api == widget.api) return;
    _epoch++;
    _profiles = const [];
    _credential = null;
    _selectedId = null;
    _error = null;
    _authError = null;
    _notice = null;
    _loading = false;
    _busy = false;
    _unsupported = false;
    _creating = false;
    _pin.clear();
    _newPin.clear();
    _name.clear();
    // didUpdateWidget runs during build; reload after this frame.
    unawaited(
      Future<void>.microtask(() async {
        if (mounted) await _reload();
      }),
    );
  }

  @override
  void dispose() {
    _epoch++;
    _name.dispose();
    _pin.dispose();
    _newPin.dispose();
    super.dispose();
  }

  CinemaProfile? get _selectedProfile {
    for (final profile in _profiles) {
      if (profile.id == _selectedId) return profile;
    }
    return null;
  }

  Future<void> _reload() async {
    final api = widget.api;
    if (api == null) return;
    final epoch = ++_epoch;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
        _authError = null;
      });
    }
    CinemaCredential? credential;
    try {
      credential = await _store.loadCredential(api.profile.origin);
    } catch (_) {
      credential = null;
    }
    if (!mounted || epoch != _epoch) return;
    final saved = credential;
    if (saved != null) {
      setState(() {
        _credential = saved;
        _selectedId = saved.profileId;
      });
    }
    try {
      final profiles = await CinemaApi.of(api).listProfiles();
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loading = false;
        _unsupported = false;
        _profiles = profiles;
        _credential = credential;
        _selectedId = profiles.any((p) => p.id == _selectedId)
            ? _selectedId
            : (profiles.isEmpty ? null : profiles.first.id);
        _creating = profiles.isEmpty;
      });
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      if (cinemaUnsupportedError(error)) {
        setState(() {
          _loading = false;
          _unsupported = true;
          _credential = credential;
        });
        return;
      }
      setState(() {
        _loading = false;
        _credential = credential;
        _error = cinemaErrorText(error);
      });
    }
  }

  void _select(CinemaProfile profile) {
    if (_busy || _selectedId == profile.id) return;
    _pin.clear();
    setState(() {
      _selectedId = profile.id;
      _authError = null;
      _notice = null;
    });
  }

  void _toggleCreating(bool creating) {
    if (_busy) return;
    if (creating) {
      _newPin.clear();
      _name.clear();
    }
    setState(() {
      _creating = creating;
      _authError = null;
      _notice = null;
    });
  }

  Future<void> _createProfile() async {
    final api = widget.api;
    if (api == null || _busy) return;
    final name = _name.text.trim();
    final pin = _newPin.text.trim();
    if (name.isEmpty || name.runes.length > 24) {
      setState(() => _authError = '档案名称需为 1–24 个字符');
      return;
    }
    if (pin.isNotEmpty && !cinemaValidPin(pin)) {
      setState(() => _authError = 'PIN 需为 4–8 位数字，或留空');
      return;
    }
    await _authenticate(
      () => CinemaApi.of(api).createProfile(name, pin: pin),
      api,
    );
  }

  Future<void> _unlockProfile(CinemaProfile profile) async {
    final api = widget.api;
    if (api == null || _busy) return;
    final pin = _pin.text.trim();
    if (profile.hasPin && !cinemaValidPin(pin)) {
      setState(() => _authError = '请输入 4–8 位数字 PIN');
      return;
    }
    if (!profile.hasPin && pin.isNotEmpty && !cinemaValidPin(pin)) {
      setState(() => _authError = 'PIN 需为 4–8 位数字');
      return;
    }
    await _authenticate(
      () => CinemaApi.of(api).unlockProfile(profile.id, pin: pin),
      api,
    );
  }

  Future<void> _authenticate(
    Future<CinemaAuth> Function() request,
    ServerApi api,
  ) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _authError = null;
      _notice = null;
    });
    try {
      final auth = await request();
      final credential = auth.credential;
      var saved = true;
      try {
        await _store.saveCredential(api.profile.origin, credential);
      } catch (_) {
        saved = false;
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _credential = credential;
        _selectedId = auth.profile.id;
        _creating = false;
        _authError = null;
        _pin.clear();
        _newPin.clear();
        _name.clear();
        final index = _profiles.indexWhere((p) => p.id == auth.profile.id);
        if (index >= 0) {
          _profiles = [..._profiles]..[index] = auth.profile;
        } else {
          _profiles = [..._profiles, auth.profile];
        }
        _notice = saved
            ? '已选择「${auth.profile.displayName}」，这台 Mac 播放时会自动续播并同步进度。'
            : '已解锁，但本机安全存储不可用，档案令牌未保存；下次播放前需要重新解锁。';
      });
    } catch (error) {
      if (!mounted) return;
      if (cinemaUnsupportedError(error)) {
        setState(() {
          _busy = false;
          _unsupported = true;
        });
        return;
      }
      setState(() {
        _busy = false;
        _authError = cinemaErrorText(error);
      });
    }
  }

  Future<void> _disconnect() async {
    final api = widget.api;
    if (api == null || _busy) return;
    setState(() {
      _busy = true;
      _authError = null;
      _notice = null;
    });
    var cleared = true;
    try {
      await _store.clearCredential(api.profile.origin);
    } catch (_) {
      cleared = false;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (cleared) _credential = null;
      _authError = cleared ? null : '无法清除本机保存的档案令牌';
      _notice = cleared ? '已断开同步，这台 Mac 之后的播放不会读取或上报观影进度。' : null;
    });
  }

  Widget _hint(String text) => Text(
    _ui(context, text),
    style: TextStyle(
      fontSize: 12.5,
      height: 1.45,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );

  Widget _banner(String text, {Widget? trailing}) => Container(
    padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.errorContainer
          .withValues(alpha: .35),
      borderRadius: BorderRadius.circular(9),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 12.5,
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        ),
        ?trailing,
      ],
    ),
  );

  Widget _connectView() {
    final colors = Theme.of(context).colorScheme;
    return Center(
      key: const ValueKey('cinema-connect-required'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.movie_filter_outlined, size: 46, color: colors.primary),
            const SizedBox(height: 12),
            const _UiLabel('影院协同', style: _settingsHeading),
            const SizedBox(height: 8),
            Text(
              _ui(context, '请先连接服务器，再使用影院协同。'),
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13.5),
            ),
            const SizedBox(height: 6),
            Text(
              _ui(
                context,
                '连接星巡服务器后，可以在这里选择或创建观影档案；播放片库影片时，这台 Mac 会读取并上报与 Apple TV、iPhone 共享的播放进度。',
              ),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _upgradeView() {
    final colors = Theme.of(context).colorScheme;
    return Center(
      key: const ValueKey('cinema-upgrade'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.system_update_alt_rounded,
              size: 46,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            const _UiLabel('请升级服务端', style: _settingsHeading),
            const SizedBox(height: 8),
            Text(
              _ui(context, '此服务器未启用多设备协同。升级后返回本页并点击「重试」即可启用；本机记录与单服务器播放不受影响。'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const ValueKey('cinema-retry'),
              onPressed: _loading ? null : _reload,
              icon: const Icon(Icons.refresh_rounded, size: 17),
              label: const _UiLabel('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _profileRow(CinemaProfile profile, {required bool selected}) {
    final colors = Theme.of(context).colorScheme;
    return InkWell(
      key: ValueKey('cinema-profile-${profile.id}'),
      borderRadius: BorderRadius.circular(8),
      onTap: _busy ? null : () => _select(profile),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        child: Row(
          children: [
            CircleAvatar(
              radius: 14,
              backgroundColor: profile.swatch,
              child: Text(
                profile.initial,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                profile.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                  color: colors.onSurface,
                ),
              ),
            ),
            if (profile.hasPin)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Icon(
                  Icons.lock_outline,
                  size: 15,
                  color: colors.onSurfaceVariant,
                ),
              ),
            if (_credential?.profileId == profile.id)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  _ui(context, '当前'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 18,
              color: selected ? colors.primary : colors.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final api = widget.api;
    if (api == null) return _connectView();
    if (_unsupported) return _upgradeView();
    final colors = Theme.of(context).colorScheme;
    final credential = _credential;
    final selected = _selectedProfile;
    return SingleChildScrollView(
      key: ValueKey('cinema-${api.profile.origin}'),
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(child: _UiLabel('影院协同', style: _settingsHeading)),
              if (_loading)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
          const SizedBox(height: 6),
          _hint('在 Mac 上播放片库影片时，自动从同一观影档案的上次位置继续，并把播放进度同步给 Apple TV 与 iPhone。'),
          const SizedBox(height: 14),
          if (_error != null) ...[
            _banner(
              '无法读取观影档案：$_error',
              trailing: FilledButton(
                onPressed: _loading ? null : _reload,
                child: const _UiLabel('重试'),
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (credential != null) ...[
            Card(
              key: const ValueKey('cinema-current'),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _SettingsRow(
                  '当前观影档案',
                  detail: '${credential.displayName} · 这台 Mac 播放时读取并上报进度',
                  control: TextButton(
                    key: const ValueKey('cinema-disconnect'),
                    onPressed: _busy ? null : _disconnect,
                    child: const _UiLabel('断开同步'),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
          ],
          Row(
            children: [
              Expanded(
                child: _UiLabel(
                  credential == null ? '选择观影档案' : '切换观影档案',
                  style: _settingsSubheading,
                ),
              ),
              TextButton.icon(
                key: const ValueKey('cinema-refresh'),
                onPressed: _busy || _loading ? null : _reload,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const _UiLabel('刷新'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (_loading && _profiles.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_profiles.isEmpty)
            _hint('这台服务器还没有观影档案。创建一个档案后，Apple TV、iPhone 与 Mac 就能共享播放进度。')
          else
            Card(
              key: const ValueKey('cinema-profiles'),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Column(
                  children: [
                    for (final profile in _profiles)
                      _profileRow(profile, selected: profile.id == _selectedId),
                  ],
                ),
              ),
            ),
          if (selected != null && _credential?.profileId != selected.id) ...[
            const SizedBox(height: 12),
            if (selected.hasPin) ...[
              TextField(
                key: const ValueKey('cinema-pin'),
                controller: _pin,
                enabled: !_busy,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                maxLength: 8,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _unlockProfile(selected),
                decoration: InputDecoration(
                  labelText: _ui(context, '档案 PIN'),
                  hintText: _ui(context, '4–8 位数字'),
                  prefixIcon: const Icon(Icons.lock_outline, size: 18),
                  counterText: '',
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
            ] else
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _hint('此档案未设置 PIN，直接解锁即可。'),
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                key: const ValueKey('cinema-unlock'),
                onPressed: _busy ? null : () => _unlockProfile(selected),
                icon: const Icon(Icons.lock_open_rounded, size: 17),
                label: _UiLabel(_busy ? '正在解锁…' : '解锁并同步'),
              ),
            ),
          ],
          if (_authError != null) ...[
            const SizedBox(height: 10),
            Text(
              _authError!,
              key: const ValueKey('cinema-error'),
              style: TextStyle(fontSize: 12.5, color: colors.error),
            ),
          ],
          if (_notice != null) ...[
            const SizedBox(height: 10),
            Text(
              _notice!,
              key: const ValueKey('cinema-notice'),
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 22),
          Row(
            children: [
              const Expanded(
                child: _UiLabel('新建观影档案', style: _settingsSubheading),
              ),
              if (_profiles.isNotEmpty || !_creating)
                TextButton.icon(
                  key: const ValueKey('cinema-new-toggle'),
                  onPressed: _busy ? null : () => _toggleCreating(!_creating),
                  icon: Icon(
                    _creating ? Icons.expand_less_rounded : Icons.add_rounded,
                    size: 17,
                  ),
                  label: _UiLabel(_creating ? '收起' : '新建'),
                ),
            ],
          ),
          if (_creating) ...[
            const SizedBox(height: 6),
            _hint('为家人或自己建一个档案。使用同一个档案的设备会看到相同的播放进度。'),
            const SizedBox(height: 10),
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      key: const ValueKey('cinema-name'),
                      controller: _name,
                      enabled: !_busy,
                      maxLength: 24,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        labelText: _ui(context, '档案名称'),
                        hintText: _ui(context, '例如：客厅'),
                        prefixIcon: const Icon(Icons.badge_outlined, size: 18),
                        counterText: '',
                        isDense: true,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('cinema-new-pin'),
                      controller: _newPin,
                      enabled: !_busy,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      maxLength: 8,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _createProfile(),
                      decoration: InputDecoration(
                        labelText: _ui(context, 'PIN（选填）'),
                        helperText: _ui(context, '4–8 位数字；设置后切换档案时需要输入'),
                        prefixIcon: const Icon(Icons.lock_outline, size: 18),
                        counterText: '',
                        isDense: true,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton(
                        key: const ValueKey('cinema-create'),
                        onPressed: _busy ? null : _createProfile,
                        child: _UiLabel(_busy ? '正在创建…' : '创建并使用'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
