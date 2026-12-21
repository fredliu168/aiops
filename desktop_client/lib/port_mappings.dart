part of 'main.dart';

class PortMappings extends ChangeNotifier {
  PortMappings(this.api);
  final ServerApi api;
  final _rules = <int, int>{};
  final _running = <int, BrowserProxyServer>{};
  final _errors = <int, String>{};
  bool _closed = false;
  bool _busy = false;
  bool _loaded = false;
  String get _key => 'tcpMappings.${api.profile.id}.${api.profile.origin}';
  bool get secure => api._origin.scheme == 'https';
  Map<int, int> get rules => Map.unmodifiable(_rules);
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
      if (parts.length != 2) continue;
      final local = int.tryParse(parts.first) ?? 0;
      final remote = int.tryParse(parts.last) ?? 0;
      if (_valid(local) && _valid(remote)) _rules[local] = remote;
    }
    _loaded = true;
  });

  Future<void> _save(Map<int, int> next) async {
    if (!_loaded) throw StateError('请先加载映射');
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setStringList(_key, [
      for (final e in next.entries) '${e.key}:${e.value}',
    ])) {
      throw StateError('保存映射失败');
    }
    _rules
      ..clear()
      ..addAll(next);
  }

  Future<void> add(int local, int remote) => _run(() async {
    if (!_valid(local) || !_valid(remote)) throw StateError('端口范围为 1–65535');
    if (_rules.containsKey(local)) throw StateError('本地端口已配置');
    await _save({..._rules, local: remote});
  });

  Future<void> remove(int local) => _run(() async {
    if (active(local)) throw StateError('请先停止映射');
    await _save({..._rules}..remove(local));
    _errors.remove(local);
  });

  Future<void> start(int local) => _run(() async {
    if (!secure) throw StateError('请使用 HTTPS 连接服务器');
    final remote = _rules[local];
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
    } catch (_) {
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

class _MappingDialog extends StatefulWidget {
  const _MappingDialog(this.mappings);
  final PortMappings mappings;
  @override
  State<_MappingDialog> createState() => _MappingDialogState();
}

class _MappingDialogState extends State<_MappingDialog> {
  final remote = TextEditingController(text: '22');
  final local = TextEditingController(text: '51235');
  String error = '';
  @override
  void initState() {
    super.initState();
    unawaited(run(widget.mappings.load));
  }

  Future<void> run(Future<void> Function() action) async {
    try {
      await action();
      if (mounted) setState(() => error = '');
    } catch (e) {
      if (mounted) {
        setState(() => error = e is StateError ? e.message : e.toString());
      }
    }
  }

  @override
  void dispose() {
    remote.dispose();
    local.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.mappings;
    final en = _english(context);
    Widget field(TextEditingController controller, String label) => Expanded(
      child: TextField(
        controller: controller,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(labelText: label),
      ),
    );
    return MacDialog(
      width: 560,
      title: Text(en ? 'TCP port mapping' : 'TCP 端口映射'),
      content: ListenableBuilder(
        listenable: m,
        builder: (context, _) {
          final enabled = m._loaded && !m._busy && !m._closed;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                en
                    ? 'Both ends use 127.0.0.1. Disconnecting stops all mappings.'
                    : '两端均使用 127.0.0.1。断开服务器连接后，所有映射停止，配置保留。',
              ),
              if (!m.secure)
                Text(
                  en
                      ? 'Connect via HTTPS to start forwarding.'
                      : '请通过 HTTPS 连接服务器后启动映射。',
                ),
              Row(
                children: [
                  field(remote, en ? 'Server port' : '服务器端口'),
                  const Padding(
                    padding: EdgeInsets.all(12),
                    child: Icon(Icons.arrow_forward),
                  ),
                  field(local, en ? 'Local port' : '本地端口'),
                  TextButton(
                    onPressed: enabled
                        ? () => run(
                            () => m.add(
                              int.tryParse(local.text.trim(), radix: 10) ?? 0,
                              int.tryParse(remote.text.trim(), radix: 10) ?? 0,
                            ),
                          )
                        : null,
                    child: Text(en ? 'Add' : '添加'),
                  ),
                ],
              ),
              if (error.isNotEmpty)
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              for (final e in m.rules.entries) ...[
                const Divider(),
                Row(
                  children: [
                    Expanded(child: Text('${e.value} → 127.0.0.1:${e.key}')),
                    TextButton(
                      onPressed: enabled && m.secure
                          ? () => run(
                              () => m.active(e.key)
                                  ? m.stop(e.key)
                                  : m.start(e.key),
                            )
                          : null,
                      child: Text(
                        m.active(e.key)
                            ? (en ? 'Stop' : '停止')
                            : (en ? 'Start' : '启动'),
                      ),
                    ),
                    IconButton(
                      tooltip: en ? 'Remove' : '删除',
                      onPressed: enabled && !m.active(e.key)
                          ? () => run(() => m.remove(e.key))
                          : null,
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ],
                ),
                if (m._errors[e.key] != null) Text(m._errors[e.key]!),
              ],
            ],
          );
        },
      ),
    );
  }
}
