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
  final VoidCallback? sshDisconnect;
  final ValueChanged<ServerProfile> edit, remove, connect;

  @override
  State<_ServerList> createState() => _ServerListState();
}

class _ServerListState extends State<_ServerList> {
  final search = TextEditingController();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final secondary = dark ? Colors.white60 : Colors.black54;
    final chrome = dark ? const Color(0xff29292b) : const Color(0xfff6f6f7);
    final query = search.text.trim().toLowerCase();
    final sshRows = widget.sshProfiles.indexed
        .where((item) => item.$2.label.toLowerCase().contains(query))
        .toList();
    final rows = widget.servers
        .where(
          (s) =>
              s.name.toLowerCase().contains(query) ||
              s.origin.toLowerCase().contains(query),
        )
        .toList();
    final desktop = _Appearance.of(context)?.desktop ?? false;

    Widget toolbar(bool narrow) => ColoredBox(
      color: chrome,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            if (!desktop && !narrow) ...[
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
              const Spacer(),
            ],
            Expanded(
              flex: desktop || narrow ? 1 : 2,
              child: Align(
                alignment: Alignment.centerLeft,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: SizedBox(
                    height: 30,
                    child: TextField(
                      controller: search,
                      onChanged: (_) => setState(() {}),
                      style: const TextStyle(fontSize: 13),
                      decoration: InputDecoration(
                        hintText: _ui(context, '搜索'),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 7),
                        filled: true,
                        fillColor: dark
                            ? Colors.white10
                            : const Color(0x0e000000),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                        prefixIcon: const Icon(Icons.search, size: 17),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 30,
                        ),
                        suffixIconConstraints: const BoxConstraints.tightFor(
                          width: 28,
                          height: 28,
                        ),
                        suffixIcon: search.text.isEmpty
                            ? null
                            : IconButton(
                                padding: EdgeInsets.zero,
                                tooltip: _ui(context, '清除搜索'),
                                icon: const Icon(Icons.cancel, size: 15),
                                onPressed: () => setState(search.clear),
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            IconButton(
              tooltip: _ui(context, '刷新'),
              onPressed:
                  widget.servers.isEmpty ||
                      widget.servers.any((s) => widget.online[s.id] == null)
                  ? null
                  : widget.refresh,
              icon: const Icon(Icons.refresh_rounded, size: 19),
            ),
            const SizedBox(width: 6),
            if (widget.sshDisconnect != null)
              IconButton(
                tooltip: _english(context) ? 'Disconnect SSH' : '断开 SSH',
                icon: const Icon(Icons.link_off, size: 18),
                onPressed: widget.sshDisconnect,
              ),
            TextButton(
              onPressed: widget.connecting == null
                  ? () => widget.sshConnect(-1)
                  : null,
              child: const Text("+ SSH"),
            ),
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
                textStyle: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
              onPressed: widget.add,
              icon: const Icon(Icons.add, size: 16),
              label: const _UiLabel('添加服务器'),
            ),
          ],
        ),
      ),
    );
    Widget emptyState() => Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (query.isEmpty)
              Image.asset(
                'assets/macos-icons/servers.png',
                width: 78,
                height: 78,
              )
            else
              Icon(Icons.search_rounded, size: 46, color: secondary),
            const SizedBox(height: 12),
            _UiLabel(
              query.isEmpty ? '还没有添加服务器' : '没有匹配项',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            if (query.isEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _ui(context, '点击右上角「添加服务器」，填写服务器 URL 和连接密钥。'),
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
          return Column(
            children: [
              toolbar(narrow),
              const Divider(height: 1, thickness: 0.5),
              Expanded(
                child: widget.loading
                    ? const Center(child: CircularProgressIndicator.adaptive())
                    : rows.isEmpty && sshRows.isEmpty
                    ? emptyState()
                    : ListView.builder(
                        padding: const EdgeInsets.all(8),
                        itemCount: rows.length + sshRows.length,
                        itemBuilder: (context, i) {
                          if (i < rows.length) return serverRow(i, narrow);
                          final (index, record) = sshRows[i - rows.length];
                          return ListTile(
                            leading: const Icon(Icons.terminal),
                            title: Text(
                              record.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              record.connectOnStartup
                                  ? (_english(context)
                                        ? 'SSH · Connect on startup'
                                        : 'SSH · 启动时自动连接')
                                  : record.hasPassword
                                  ? (_english(context)
                                        ? 'SSH · Password saved'
                                        : 'SSH · 已保存密码')
                                  : 'SSH',
                            ),
                            trailing: IconButton(
                              tooltip: _english(context)
                                  ? 'Edit SSH connection'
                                  : '编辑 SSH 连接',
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              onPressed: widget.connecting == null
                                  ? () => widget.sshEdit(index)
                                  : null,
                            ),
                            enabled: widget.connecting == null,
                            onTap: () => widget.sshConnect(index),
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
                  _ui(context, '服务器清单保存在本机。连接密钥默认仅保留在应用运行期间。'),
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
