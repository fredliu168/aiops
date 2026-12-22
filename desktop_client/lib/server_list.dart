part of 'main.dart';

class _ServerList extends StatefulWidget {
  const _ServerList({
    required this.servers,
    required this.loading,
    required this.online,
    required this.connecting,
    required this.add,
    required this.edit,
    required this.remove,
    required this.connect,
    required this.sshProfiles,
    required this.activeSshId,
    required this.sshConnect,
    required this.sshEdit,
    required this.sshDisconnect,
    required this.refresh,
  });

  final List<ServerProfile> servers;
  final bool loading;
  final Map<String, bool?> online;
  final String? connecting;
  final VoidCallback add, refresh;
  final List<SshProfile> sshProfiles;
  final ValueChanged<int> sshConnect, sshEdit;
  final String? activeSshId;
  final VoidCallback sshDisconnect;
  final ValueChanged<ServerProfile> edit, remove, connect;

  @override
  State<_ServerList> createState() => _ServerListState();
}

class _ServerListState extends State<_ServerList> {
  final serverSearch = TextEditingController();
  final sshSearch = TextEditingController();
  bool get _preferSsh =>
      widget.activeSshId != null ||
      (widget.servers.isEmpty && widget.sshProfiles.isNotEmpty);
  late bool sshTab = _preferSsh;

  @override
  void didUpdateWidget(_ServerList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading && !widget.loading) sshTab = _preferSsh;
  }

  @override
  void dispose() {
    serverSearch.dispose();
    sshSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final secondary = dark ? Colors.white60 : Colors.black54;
    final chrome = dark ? const Color(0xff29292b) : const Color(0xfff6f6f7);
    final search = sshTab ? sshSearch : serverSearch;
    final query = search.text.trim().toLowerCase();
    // Keep the original profile index for editing and connecting after a search.
    late final sshRows = widget.sshProfiles.indexed
        .where((item) => item.$2.label.toLowerCase().contains(query))
        .toList();
    late final rows = widget.servers
        .where(
          (s) =>
              s.name.toLowerCase().contains(query) ||
              s.origin.toLowerCase().contains(query),
        )
        .toList();
    final rowCount = sshTab ? sshRows.length : rows.length;
    final desktop = _Appearance.of(context)?.desktop ?? false;

    Widget toolbar(double width) {
      final compact =
          width < 500 || MediaQuery.textScalerOf(context).scale(13) > 18;
      final tabs = _SettingsSegments<bool>(
        choices: const {false: '默认', true: 'SSH'},
        value: sshTab,
        onChanged: (value) => setState(() => sshTab = value),
      );
      final actions = Row(
        children: [
          if (!desktop && !compact && width >= 680) ...[
            Image.asset(
              'assets/macos-icons/servers.png',
              width: 28,
              height: 28,
            ),
            const SizedBox(width: 8),
            const _UiLabel(
              '我的服务器',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: 18),
          ],
          if (!compact) ...[tabs, const SizedBox(width: 14)],
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 280),
                child: _MacPanelSearch(
                  controller: search,
                  hint: sshTab && width >= 600 && !compact
                      ? '搜索名称、主机或用户名'
                      : '搜索',
                  onChanged: () => setState(() {}),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (!sshTab)
            IconButton(
              tooltip: _ui(context, '刷新'),
              onPressed:
                  widget.servers.isEmpty ||
                      widget.servers.any((s) => widget.online[s.id] == null)
                  ? null
                  : widget.refresh,
              icon: const Icon(Icons.refresh_rounded, size: 19),
            )
          else if (widget.activeSshId != null)
            IconButton(
              tooltip: _english(context) ? 'Disconnect SSH' : '断开 SSH',
              icon: const Icon(Icons.link_off, size: 18),
              onPressed: widget.sshDisconnect,
            ),
          const SizedBox(width: 6),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xff007aff),
              foregroundColor: Colors.white,
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: 11),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(7),
              ),
              textStyle: Theme.of(context).textTheme.labelMedium?.copyWith(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                letterSpacing: 0,
              ),
            ),
            onPressed: !sshTab
                ? widget.add
                : widget.connecting == null
                ? () => widget.sshConnect(-1)
                : null,
            icon: sshTab ? null : const Icon(Icons.add, size: 16),
            label: sshTab ? const Text('+ SSH') : const _UiLabel('添加服务器'),
          ),
        ],
      );
      return ColoredBox(
        color: chrome,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (compact) ...[tabs, const SizedBox(height: 8)],
              actions,
            ],
          ),
        ),
      );
    }

    Widget emptyState() => Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (query.isEmpty)
              Image.asset(
                sshTab
                    ? 'assets/macos-icons/shell.png'
                    : 'assets/macos-icons/servers.png',
                width: 78,
                height: 78,
              )
            else
              Icon(Icons.search_rounded, size: 46, color: secondary),
            const SizedBox(height: 12),
            _UiLabel(
              query.isNotEmpty
                  ? '没有匹配项'
                  : sshTab
                  ? '还没有添加 SSH 连接'
                  : '还没有添加服务器',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            if (query.isEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _ui(
                  context,
                  sshTab
                      ? '点击右上角「+ SSH」，填写主机、端口和用户名。'
                      : '点击右上角「添加服务器」，填写服务器 URL 和连接密钥。',
                ),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: secondary),
              ),
            ],
          ],
        ),
      ),
    );
    Widget serverRow(int i, bool narrow) {
      final server = rows[i];
      final online = widget.online[server.id];
      final busy = widget.connecting == server.id;
      final VoidCallback? connect = widget.connecting == null
          ? () => widget.connect(server)
          : null;
      final status = _ui(
        context,
        online == null
            ? '检测中'
            : online
            ? '在线'
            : '离线',
      );
      return Material(
        key: ValueKey(server.id),
        color: i.isOdd ? chrome : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        child: InkWell(
          borderRadius: BorderRadius.circular(7),
          hoverColor: const Color(0x18007aff),
          onTap: connect,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              children: [
                Image.asset(
                  'assets/macos-icons/servers.png',
                  width: 36,
                  height: 36,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (server.name.isNotEmpty) ...[
                        Text(
                          server.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                      ],
                      Text(
                        server.origin,
                        softWrap: true,
                        overflow: TextOverflow.visible,
                        style: TextStyle(fontSize: 12, color: secondary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Tooltip(
                  message: status,
                  child: Icon(
                    Icons.circle,
                    size: 9,
                    color: online == null
                        ? const Color(0xffff9f0a)
                        : online
                        ? const Color(0xff34c759)
                        : const Color(0xff98989d),
                  ),
                ),
                if (!narrow) ...[
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 78,
                    child: Text(
                      status,
                      style: TextStyle(fontSize: 12, color: secondary),
                    ),
                  ),
                ],
                IconButton(
                  tooltip: _ui(context, busy ? '正在连接…' : '点击连接管理'),
                  onPressed: connect,
                  color: dark
                      ? const Color(0xff64b5ff)
                      : const Color(0xff0066ce),
                  icon: busy
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator.adaptive(
                            strokeWidth: 2,
                          ),
                        )
                      : const Icon(Icons.login_rounded, size: 19),
                ),
                MacMenuButton<void>(
                  tooltip: _ui(context, '更多操作'),
                  entries: () => [
                    MacMenuEntry.item(
                      _ui(context, '编辑服务器'),
                      icon: Icons.edit_outlined,
                      onSelected: () => widget.edit(server),
                    ),
                    const MacMenuEntry.divider(),
                    MacMenuEntry.item(
                      _ui(context, '删除服务器'),
                      icon: Icons.delete_outline,
                      onSelected: () => widget.remove(server),
                    ),
                  ],
                  child: const Padding(
                    padding: EdgeInsets.all(8),
                    child: Icon(Icons.more_horiz, size: 18),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Material(
      color: dark ? const Color(0xff1e1e20) : Colors.white,
      child: LayoutBuilder(
        builder: (context, box) {
          final narrow = box.maxWidth < 480;
          final compactSsh =
              box.maxWidth < 600 ||
              MediaQuery.textScalerOf(context).scale(13) > 16;
          return Column(
            children: [
              toolbar(box.maxWidth),
              const Divider(height: 1, thickness: 0.5),
              Expanded(
                child: widget.loading
                    ? const Center(child: CircularProgressIndicator.adaptive())
                    : rowCount == 0
                    ? emptyState()
                    : ListView.builder(
                        key: ValueKey(sshTab),
                        padding: const EdgeInsets.all(8),
                        itemCount: rowCount,
                        itemBuilder: (context, i) {
                          if (!sshTab) return serverRow(i, narrow);
                          final (index, record) = sshRows[i];
                          final id = record._mcpId;
                          return _SshServerRow(
                            profile: record,
                            active: widget.activeSshId == id,
                            busy: widget.connecting == id,
                            compact: compactSsh,
                            connect: widget.connecting == null
                                ? () => widget.sshConnect(index)
                                : null,
                            edit: widget.connecting == null
                                ? () => widget.sshEdit(index)
                                : null,
                          );
                        },
                      ),
              ),
              const Divider(height: 1, thickness: 0.5),
              Container(
                color: chrome,
                width: double.infinity,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                child: Text(
                  _ui(
                    context,
                    sshTab
                        ? 'SSH 连接保存在本机，已保存的密码由系统安全存储保管。'
                        : '服务器清单保存在本机。连接密钥默认仅保留在应用运行期间。',
                  ),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: secondary, fontSize: 11),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _SshServerRow extends StatelessWidget {
  const _SshServerRow({
    required this.profile,
    required this.active,
    required this.busy,
    required this.compact,
    required this.connect,
    required this.edit,
  });

  final SshProfile profile;
  final bool active, busy, compact;
  final VoidCallback? connect, edit;

  Widget _line(String text, TextStyle style) => Tooltip(
    message: text,
    excludeFromSemantics: true,
    child: Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final secondary = dark ? const Color(0xffb3b3ba) : const Color(0xff62626b);
    final accent = dark ? const Color(0xff70b9ff) : const Color(0xff0065c8);
    final iconSize = compact ? 38.0 : 44.0;
    final named = profile.name.isNotEmpty;
    final (icon, detail, detailColor) = profile.connectOnStartup
        ? (Icons.bolt_rounded, '启动时自动连接', accent)
        : profile.hasPassword
        ? (Icons.key_rounded, '已保存密码', secondary)
        : (Icons.key_off_outlined, '未保存密码', secondary);
    final loginInfo = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 15, color: detailColor),
        const SizedBox(width: 4),
        Flexible(
          child: _line(
            _ui(context, detail),
            TextStyle(fontSize: 12, color: detailColor),
          ),
        ),
      ],
    );
    final title = Row(
      children: [
        Flexible(
          child: _line(
            named ? profile.name : profile.address,
            TextStyle(
              fontSize: compact ? 14 : 15,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
            ),
          ),
        ),
        if (active) ...[
          const SizedBox(width: 8),
          Tooltip(
            message: _ui(context, '已连接'),
            child: const Icon(Icons.circle, size: 8, color: Color(0xff34c759)),
          ),
          if (!compact) ...[
            const SizedBox(width: 4),
            _UiLabel('已连接', style: TextStyle(fontSize: 12, color: secondary)),
          ],
        ],
      ],
    );
    final radius = BorderRadius.circular(10);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 3, 4, 5),
      child: Material(
        color: active ? accent.withValues(alpha: .06) : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(
            color: active
                ? accent.withValues(alpha: .32)
                : dark
                ? Colors.white12
                : const Color(0xffe5e5ea),
          ),
        ),
        child: InkWell(
          borderRadius: radius,
          hoverColor: accent.withValues(alpha: .06),
          onTap: connect,
          child: Padding(
            padding: compact
                ? const EdgeInsets.symmetric(horizontal: 6, vertical: 10)
                : const EdgeInsets.fromLTRB(12, 12, 8, 12),
            child: Row(
              children: [
                Image.asset(
                  'assets/macos-icons/shell.png',
                  width: iconSize,
                  height: iconSize,
                ),
                SizedBox(width: compact ? 8 : 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      title,
                      if (named) ...[
                        const SizedBox(height: 3),
                        _line(
                          profile.address,
                          TextStyle(
                            fontSize: compact ? 12 : 12.5,
                            letterSpacing: 0,
                            color: secondary,
                            fontFamily: 'monospace',
                            fontFamilyFallback: const ['Menlo', 'Consolas'],
                          ),
                        ),
                      ],
                      if (compact) ...[const SizedBox(height: 3), loginInfo],
                    ],
                  ),
                ),
                if (compact)
                  const SizedBox(width: 6)
                else ...[
                  const SizedBox(width: 12),
                  loginInfo,
                  const SizedBox(width: 14),
                ],
                if (busy)
                  Tooltip(
                    message: _ui(context, '正在连接…'),
                    child: const Padding(
                      padding: EdgeInsets.all(10),
                      child: SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator.adaptive(
                          strokeWidth: 2,
                        ),
                      ),
                    ),
                  )
                else
                  _MacPanelAction(
                    active ? '重新连接' : '连接',
                    active ? Icons.refresh_rounded : Icons.login_rounded,
                    primary: true,
                    iconOnly: compact,
                    onPressed: connect,
                  ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: _ui(context, '编辑 SSH 连接'),
                  onPressed: edit,
                  color: secondary,
                  icon: const Icon(Icons.edit_outlined, size: 18),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
