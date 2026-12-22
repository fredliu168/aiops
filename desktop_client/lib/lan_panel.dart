part of 'main.dart';

class _LanPanel extends StatefulWidget {
  const _LanPanel({required this.onSsh});
  final ValueChanged<String> onSsh;
  @override
  State<_LanPanel> createState() => _LanPanelState();
}

class _LanPanelState extends State<_LanPanel> {
  static const _storageKey = 'xingxun.lan.panel.v1';
  final input = TextEditingController();
  String? secret;
  Timer? timer;
  bool busy = false;
  LanStatus? status;
  String? error;
  String tr(String zh, String en) => _english(context) ? en : zh;

  @override
  void initState() {
    super.initState();
    load();
    timer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (secret != null && !busy) unawaited(refresh());
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    input.dispose();
    super.dispose();
  }

  Future<void> load() async {
    try {
      final saved = await _secureStorage.read(key: _storageKey);
      if (!mounted || saved == null || busy || secret != null) return;
      setState(() => secret = saved);
      await refresh();
    } catch (_) {
      if (mounted) {
        setState(() => error = tr('无法读取本机安全存储', 'Cannot read secure storage'));
      }
    }
  }

  Future<void> refresh([LanCommand cmd = LanCommand.status]) async {
    if (busy) return;
    final key = secret ?? input.text.trim();
    if (!LanClient.validKey(key)) {
      setState(
        () => error = tr(
          '请输入 64 位十六进制控制码',
          'Enter the 64-digit hexadecimal control key',
        ),
      );
      return;
    }
    setState(() => busy = true);
    try {
      final state = await LanClient.call(key, cmd);
      if (!mounted) return;
      if (secret == null) {
        await _secureStorage.write(key: _storageKey, value: key);
        if (!mounted) return;
        input.clear();
        secret = key;
      }
      status = state;
      error = null;
    } on SocketException {
      status = null;
      if (mounted) {
        error = tr(
          '未连接本机组网进程，请先启动 xingxun-lan node。',
          'Start xingxun-lan node on this computer.',
        );
      }
    } on TimeoutException {
      status = null;
      if (mounted) error = tr('本机组网进程响应超时', 'Local agent timed out');
    } on FormatException {
      status = null;
      if (mounted) {
        error = tr(
          '验证失败，请检查本机控制码和进程版本。',
          'Check your control key and agent version.',
        );
      }
    } catch (_) {
      status = null;
      if (mounted) {
        error = tr(
          '无法读取组网状态或保存控制码',
          'Could not read status or save control key',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> forget() async {
    setState(() => busy = true);
    try {
      await _secureStorage.delete(key: _storageKey);
      secret = null;
      status = null;
      error = null;
    } catch (_) {
      if (mounted) error = tr('无法清除控制码', 'Could not forget control key');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = status;
    final colors = Theme.of(context).colorScheme;
    final path = switch (s?.path) {
      'direct' =>
        s!.sameLan ? tr('局域网直连', 'Direct LAN') : tr('P2P 直连', 'Direct P2P'),
      'relay' => tr('服务器中转', 'Relayed'),
      'paused' => tr('已暂停', 'Paused'),
      'waiting' => tr('等待对端加入', 'Waiting for peer'),
      'retrying' => tr('连接中断，正在重试', 'Reconnecting'),
      _ => tr('正在连接', 'Connecting'),
    };
    Widget line(String name, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(name, style: TextStyle(color: colors.onSurfaceVariant)),
          ),
          const SizedBox(width: 8),
          Flexible(child: Text(value, textAlign: TextAlign.end)),
        ],
      ),
    );
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(
          tr('异地组网', 'Private network'),
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        if (secret == null) ...[
          Text(
            tr(
              '在本机启动星巡组网进程，使用 panel-key 命令获取本机控制码。绑定后可查看连接路径、暂停互访或切换中转方式。',
              'Start the local network agent and obtain the control key with panel-key. Pair to see the path, pause traffic or change relay mode.',
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: input,
            enabled: !busy,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: tr('本机控制码', 'Local control key'),
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => refresh(),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              onPressed: busy ? null : () => refresh(),
              child: Text(tr('绑定本机', 'Pair this computer')),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            tr(
              '控制码验证后保存在系统安全存储中。请勿填写服务器密钥。',
              'The verified key is kept in secure storage. Do not enter the server key.',
            ),
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ],
        if (error != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(error!, style: TextStyle(color: colors.error)),
          ),
        if (s != null) ...[
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.hub_rounded,
                        color: s.online
                            ? colors.primary
                            : colors.onSurfaceVariant,
                        size: 21,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          path,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (s.rtt != null) Text('${s.rtt} ms'),
                    ],
                  ),
                  const Divider(height: 22),
                  line(tr('本机虚拟 IP', 'Local virtual IP'), s.local),
                  line(tr('对端虚拟 IP', 'Peer virtual IP'), s.peer),
                  line(tr('已发送', 'Sent'), formatBytes(s.sent)),
                  line(tr('已接收', 'Received'), formatBytes(s.received)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                onPressed: !s.online ? null : () => widget.onSsh(s.peer),
                child: Text(tr('连接 SSH', 'Connect SSH')),
              ),
              OutlinedButton(
                onPressed: () => Clipboard.setData(ClipboardData(text: s.peer)),
                child: Text(tr('复制对端 IP', 'Copy peer IP')),
              ),
              OutlinedButton(
                onPressed: busy
                    ? null
                    : () => refresh(
                        s.path == 'paused'
                            ? LanCommand.resume
                            : LanCommand.pause,
                      ),
                child: Text(
                  s.path == 'paused'
                      ? tr('恢复组网', 'Resume')
                      : tr('暂停组网', 'Pause'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(tr('仅使用服务器中转', 'Relay only')),
            subtitle: Text(
              tr(
                '默认自动尝试直连。切换时会重新连接。',
                'Automatic mode tries direct connections. Changes reconnect the link.',
              ),
            ),
            value: s.relayOnly,
            onChanged: busy
                ? null
                : (v) =>
                      refresh(v ? LanCommand.relayOnly : LanCommand.automatic),
          ),
        ],
        if (secret != null) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: busy ? null : () => refresh(),
                child: Text(tr('刷新', 'Refresh')),
              ),
              TextButton(
                onPressed: busy ? null : forget,
                child: Text(tr('忘记控制码', 'Forget control key')),
              ),
            ],
          ),
          Text(
            tr(
              '关闭星巡或忘记控制码后，组网进程仍会继续运行。',
              'Closing the app or forgetting the key leaves the agent running.',
            ),
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ],
      ],
    );
  }
}
