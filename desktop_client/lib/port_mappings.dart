part of 'main.dart';

typedef _Mapping = ({String name, int remote});

class PortMappings extends ChangeNotifier {
  PortMappings(this.api);
  final ServerApi api;
  final _rules = <int, _Mapping>{};
  final _running = <int, BrowserProxyServer>{};
  final _errors = <int, String>{};
  bool _closed = false;
  bool _busy = false;
  bool _loaded = false;
  String get _key => 'tcpMappings.${api.profile.id}.${api.profile.origin}';
  bool get secure => Uri.parse(api.profile.origin).scheme == 'https';
  Map<int, int> get rules =>
      Map.unmodifiable(_rules.map((k, v) => MapEntry(k, v.remote)));
  String? nameOf(int local) => _rules[local]?.name;
  bool active(int local) => _running.containsKey(local);
  static bool _valid(int port) => port > 0 && port <= 65535;

  Future<void> _run(Future<void> Function() work) async {
    if (_closed || _busy) throw StateError('连接已关闭或正在处理映射');
    _busy = true;
    notifyListeners();
    try {
      await work();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> load() => _run(() async {
    if (_loaded) return;
    final prefs = await SharedPreferences.getInstance();
    for (final pair in prefs.getStringList(_key) ?? <String>[]) {
      final parts = pair.split(':');
      if (parts.length < 2) continue;
      final local = int.tryParse(parts.first) ?? 0;
      final remote = int.tryParse(parts[1]) ?? 0;
      if (_valid(local) && _valid(remote)) {
        final name = parts.skip(2).join(':').trim();
        _rules[local] = (
          remote: remote,
          name: name.isEmpty ? _defaultName(remote) : name,
        );
      }
    }
    _loaded = true;
  });

  Future<void> _save(Map<int, _Mapping> next) async {
    if (!_loaded) throw StateError('请先加载映射');
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setStringList(_key, [
      for (final e in next.entries)
        '${e.key}:${e.value.remote}:${e.value.name}',
    ])) {
      throw StateError('保存映射失败');
    }
    _rules
      ..clear()
      ..addAll(next);
  }

  static String _defaultName(int port) => port == 22 ? 'SSH' : 'TCP $port';

  Future<void> add(int local, int remote, {String? name}) =>
      _put(null, local, remote, name ?? _defaultName(remote));

  Future<void> edit(int original, int local, int remote, String name) =>
      _put(original, local, remote, name);

  Future<void> _put(int? original, int local, int remote, String name) => _run(
    () async {
      if (name.trim().isEmpty) throw StateError('请填写名称');
      if (!_valid(local) || !_valid(remote)) throw StateError('端口范围为 1–65535');
      if (original != null &&
          (!_rules.containsKey(original) || active(original))) {
        throw StateError('映射不存在或正在运行');
      }
      if (original != local && _rules.containsKey(local)) {
        throw StateError('本地端口已配置');
      }
      final next = {..._rules};
      if (original != null && original != local) next.remove(original);
      next[local] = (name: name.trim(), remote: remote);
      await _save(next);
      _errors.remove(original);
    },
  );

  Future<void> remove(int local) => _run(() async {
    if (active(local)) throw StateError('请先停止映射');
    await _save({..._rules}..remove(local));
    _errors.remove(local);
  });

  Future<void> start(int local) => _run(() async {
    if (!secure) throw StateError('请使用 HTTPS 连接服务器');
    final remote = _rules[local]?.remote;
    if (remote == null || active(local)) throw StateError('映射不存在或已启动');
    _errors.remove(local);
    late final BrowserProxyServer proxy;
    proxy = BrowserProxyServer(
      api,
      onError: (error) {
        if (_running[local] != proxy) return;
        _errors[local] = error;
        notifyListeners();
      },
    );
    try {
      await proxy._listenForMapping(local, remote);
      if (_closed) {
        await proxy.close();
        return;
      }
      _running[local] = proxy;
    } catch (e) {
      _errors[local] = e.toString();
      await proxy.close();
      rethrow;
    }
  });

  Future<void> stop(int local) => _run(() async {
    _errors.remove(local);
    await _running.remove(local)?.close();
  });

  late final desktop = RemoteDesktopSession(api);

  void close() {
    if (_closed) return;
    _closed = true;
    desktop.close();
    for (final proxy in _running.values) {
      unawaited(proxy.close());
    }
    _running.clear();
    notifyListeners();
  }
}

class _MappingPage extends StatefulWidget {
  const _MappingPage(this.mappings, {super.key});
  final PortMappings mappings;
  @override
  State<_MappingPage> createState() => _MappingPageState();
}

class _MappingPageState extends State<_MappingPage> {
  PortMappings get m => widget.mappings;
  String error = '';
  bool ascending = true;
  bool get en => _english(context);
  String message(Object e) => e is StateError ? e.message : e.toString();

  @override
  void initState() {
    super.initState();
    if (!m._loaded && !m._busy) unawaited(run(m.load));
  }

  Future<void> run(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) setState(() => error = '');
    } catch (e) {
      if (mounted) setState(() => error = message(e));
    }
  }

  Future<void> form({int? source, bool copy = false}) async {
    final rule = m._rules[source];
    final editing = rule != null && !copy;
    final title = editing
        ? (en ? 'Edit mapping' : '编辑映射')
        : copy
        ? (en ? 'Duplicate' : '创建副本')
        : (en ? 'Add mapping' : '添加映射');
    var name = rule == null
        ? 'SSH'
        : copy
        ? '${rule.name} ${en ? "copy" : "副本"}'
        : rule.name;
    var local = editing
        ? '$source'
        : !copy && !m._rules.containsKey(51235)
        ? '51235'
        : '';
    var remote = '${rule?.remote ?? 22}';
    var warning = '';
    var saving = false;
    await showMacDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          Widget field(
            String label,
            String value,
            ValueChanged<String> change, {
            bool number = false,
          }) => Padding(
            padding: const EdgeInsets.symmetric(vertical: 7),
            child: TextFormField(
              initialValue: value,
              enabled: !saving,
              onChanged: change,
              keyboardType: number ? TextInputType.number : TextInputType.text,
              decoration: InputDecoration(
                labelText: label,
                isDense: true,
                border: const OutlineInputBorder(),
              ),
            ),
          );
          Future<void> submit() async {
            if (saving) return;
            update(() => saving = true);
            try {
              final l = int.tryParse(local.trim(), radix: 10) ?? 0;
              final r = int.tryParse(remote.trim(), radix: 10) ?? 0;
              if (editing) {
                await m.edit(source!, l, r, name);
              } else {
                await m.add(l, r, name: name);
              }
              if (ctx.mounted) Navigator.pop(ctx);
              if (mounted) setState(() => error = '');
            } catch (e) {
              if (ctx.mounted) {
                update(() {
                  saving = false;
                  warning = message(e);
                });
              }
            }
          }

          return MacDialog(
            title: Text(title),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                field(en ? 'Name' : '名称', name, (v) => name = v),
                Row(
                  children: [
                    Expanded(
                      child: field(
                        en ? 'Local port' : '本地端口',
                        local,
                        (v) => local = v,
                        number: true,
                      ),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: Icon(Icons.arrow_forward, size: 16),
                    ),
                    Expanded(
                      child: field(
                        en ? 'Target port' : '目标端口',
                        remote,
                        (v) => remote = v,
                        number: true,
                      ),
                    ),
                  ],
                ),
                Text(
                  en
                      ? 'Target address   127.0.0.1 (server)'
                      : '目标地址   127.0.0.1（服务器本机）',
                ),
                if (warning.isNotEmpty)
                  Text(
                    warning,
                    style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(ctx),
                child: Text(en ? 'Cancel' : '取消'),
              ),
              FilledButton(
                onPressed: saving ? null : submit,
                child: Text(en ? 'Save' : '保存'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> remove(int port) async {
    final name = m.nameOf(port);
    final ok = await showMacDialog<bool>(
      context: context,
      builder: (ctx) => MacDialog(
        title: Text(en ? 'Delete mapping?' : '删除映射？'),
        content: Text('$name   ·   127.0.0.1:$port'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(en ? 'Cancel' : '取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(en ? 'Delete' : '删除'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await run(() => m.remove(port));
  }

  Widget actions(int port, bool enabled) {
    final active = m.active(port);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: 50,
          child: Transform.scale(
            scale: .75,
            child: Switch.adaptive(
              activeTrackColor: _settingsBlue,
              value: active,
              onChanged: enabled && m.secure
                  ? (v) => run(() => v ? m.start(port) : m.stop(port))
                  : null,
            ),
          ),
        ),
        MacMenuButton<String>(
          key: ValueKey("mapping-menu-$port"),
          enabled: enabled,
          tooltip: en ? 'More actions' : '更多操作',
          entries: () => [
            MacMenuEntry.item(
              en ? 'Edit' : '编辑',
              icon: Icons.edit_outlined,
              value: 'edit',
              enabled: !active,
            ),
            MacMenuEntry.item(
              en ? 'Duplicate' : '创建副本',
              icon: Icons.copy_outlined,
              value: 'copy',
            ),
            const MacMenuEntry.divider(),
            MacMenuEntry.item(
              en ? 'Delete' : '删除',
              icon: Icons.delete_outline,
              value: 'remove',
              enabled: !active,
            ),
          ],
          onSelected: (v) => v == 'remove'
              ? remove(port)
              : form(source: port, copy: v == 'copy'),
          child: const SizedBox.square(
            dimension: 32,
            child: Icon(Icons.more_horiz, size: 19),
          ),
        ),
      ],
    );
  }

  Widget line(int? port, bool enabled) {
    final rule = m._rules[port];
    final header = port == null;
    final active = port != null && m.active(port);
    final issue = m._errors[port];
    final colors = Theme.of(context).colorScheme;
    Widget cell(String text, {int flex = 10}) => Expanded(
      flex: flex,
      child: Tooltip(
        message: text,
        child: Text(text, overflow: TextOverflow.ellipsis, maxLines: 1),
      ),
    );
    return DefaultTextStyle(
      style: TextStyle(
        fontSize: header ? 11.5 : 13,
        color: header ? colors.onSurfaceVariant : colors.onSurface,
        fontWeight: header ? FontWeight.w500 : FontWeight.normal,
      ),
      child: SizedBox(
        height: header ? 32 : 48,
        child: Row(
          children: [
            Expanded(
              flex: 16,
              child: header
                  ? InkWell(
                      onTap: () => setState(() => ascending = !ascending),
                      child: Row(
                        children: [
                          Text(en ? 'Name' : '名称'),
                          Icon(
                            ascending
                                ? Icons.keyboard_arrow_down
                                : Icons.keyboard_arrow_up,
                            size: 16,
                          ),
                        ],
                      ),
                    )
                  : Tooltip(
                      message: rule!.name,
                      child: Text(
                        rule.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
            ),
            cell(header ? (en ? 'Local port' : '本地端口') : '$port'),
            cell(
              header ? (en ? 'Target address' : '目标地址') : '127.0.0.1',
              flex: 14,
            ),
            cell(header ? (en ? 'Target port' : '目标端口') : '${rule!.remote}'),
            Expanded(
              flex: 13,
              child: header
                  ? Text(en ? 'Status' : '映射状态')
                  : Tooltip(
                      message:
                          issue ??
                          (active
                              ? (en
                                    ? 'Listening on 127.0.0.1:$port'
                                    : '正在监听 127.0.0.1:$port')
                              : (en ? 'Stopped' : '已停止')),
                      child: Row(
                        children: [
                          Icon(
                            issue != null
                                ? Icons.error_outline
                                : active
                                ? Icons.check
                                : Icons.remove_circle_outline,
                            size: 16,
                            color: issue != null
                                ? colors.error
                                : active
                                ? const Color(0xff00b67a)
                                : colors.onSurfaceVariant,
                          ),
                          const SizedBox(width: 3),
                          Flexible(
                            child: Text(
                              issue != null
                                  ? (en ? 'Error' : '异常')
                                  : active
                                  ? (en ? 'Listening' : '监听中')
                                  : (en ? 'Stopped' : '已停止'),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
            SizedBox(
              width: 86,
              child: header
                  ? Text(en ? 'Actions' : '操作')
                  : actions(port, enabled),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: m,
    builder: (context, _) {
      final enabled = m._loaded && !m._busy && !m._closed;
      final ports = m._rules.keys.toList()
        ..sort((a, b) {
          final result = m
              .nameOf(a)!
              .toLowerCase()
              .compareTo(m.nameOf(b)!.toLowerCase());
          return (ascending ? 1 : -1) * (result == 0 ? a.compareTo(b) : result);
        });
      final colors = Theme.of(context).colorScheme;
      return ListView(
        padding: const EdgeInsets.all(18),
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  m.api.profile.name,
                  style: _settingsHeading,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 10),
              Icon(
                Icons.circle,
                size: 9,
                color: m._closed
                    ? colors.onSurfaceVariant
                    : const Color(0xff00c987),
              ),
              const SizedBox(width: 5),
              Text(
                m._closed
                    ? (en ? 'Disconnected' : '已断开')
                    : (en ? 'Connected' : '已连接'),
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 18),
          if (!m.secure)
            Text(
              en
                  ? 'Connect via HTTPS to enable mappings.'
                  : '请使用 HTTPS 连接服务器后启动映射。',
            ),
          if (error.isNotEmpty)
            Text(error, style: TextStyle(color: colors.error)),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Column(
                children: [
                  SizedBox(
                    height: 50,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            en ? 'Mappings' : '映射列表',
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: enabled ? () => form() : null,
                          icon: const Icon(Icons.add_circle_outline, size: 16),
                          label: Text(en ? 'Add' : '添加'),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  if (!m._loaded && m._busy) const LinearProgressIndicator(),
                  if (ports.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 36),
                      child: Text(
                        en
                            ? 'No mappings yet. Click Add to create one.'
                            : '暂无映射，点击「添加」创建第一条映射。',
                        style: TextStyle(
                          color: colors.onSurfaceVariant,
                          fontSize: 13,
                        ),
                      ),
                    )
                  else
                    LayoutBuilder(
                      builder: (_, c) => SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: SizedBox(
                          width: max(545, c.maxWidth),
                          child: Column(
                            children: [
                              line(null, enabled),
                              for (final port in ports) ...[
                                const Divider(height: 1),
                                line(port, enabled),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            en
                ? 'TCP · Local access only. Disconnecting stops all mappings. Turn a mapping off before editing or deleting it.'
                : '仅本机可访问 TCP 映射。断开连接后自动停止，配置保留。编辑或删除前请先关闭映射。',
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ],
      );
    },
  );
}
