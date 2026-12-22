part of 'main.dart';

class SshDialog extends StatefulWidget {
  const SshDialog({super.key});
  @override
  State<SshDialog> createState() => _SshDialogState();
}

class _SshDialogState extends State<SshDialog> {
  static const storage = 'ssh.profiles.v1';
  final name = TextEditingController(),
      host = TextEditingController(),
      port = TextEditingController(text: '22'),
      user = TextEditingController(),
      password = TextEditingController();
  List<String> profiles = [];
  int selected = -1;
  bool busy = true;
  String? error;
  String tr(String zh, String en) => _english(context) ? en : zh;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      profiles = prefs.getStringList(storage) ?? [];
      select(profiles.isEmpty ? -1 : 0);
      setState(() => busy = false);
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    }
  }

  void select(int index) {
    final p = index < 0
        ? <String, dynamic>{}
        : jsonDecode(profiles[index]) as Map<String, dynamic>;
    setState(() {
      selected = index;
      name.text = p['name'] ?? '';
      host.text = p['host'] ?? '';
      port.text = p['port'] ?? '22';
      user.text = p['user'] ?? '';
      password.clear();
      error = null;
    });
  }

  @override
  void dispose() {
    for (final c in [name, host, port, user, password]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> save({bool connect = false, bool remove = false}) async {
    final h = host.text.trim(),
        u = user.text.trim(),
        n = int.tryParse(port.text.trim(), radix: 10) ?? 0;
    if (!remove) {
      if (h.isEmpty ||
          RegExp(r'[\s/@?#]').hasMatch(h) ||
          (h.contains(':') && InternetAddress.tryParse(h) == null) ||
          u.isEmpty ||
          n < 1 ||
          n > 65535) {
        setState(
          () => error = tr(
            '请填写主机名或 IP、用户名和有效端口（1–65535）',
            'Enter a host or IP, username and port (1–65535).',
          ),
        );
        return;
      }
      if (connect && password.text.isEmpty) {
        setState(() => error = tr('请输入密码', 'Enter a password.'));
        return;
      }
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final next = [...profiles];
      var index = selected;
      if (remove) {
        final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('删除已保存的 SSH 连接？', 'Delete saved SSH profile?')),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const _UiLabel('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const _UiLabel('删除'),
              ),
            ],
          ),
        );
        if (yes != true || !mounted) return;
        next.removeAt(index);
        index = -1;
      } else {
        final record = jsonEncode({
          'name': name.text.trim(),
          'host': h,
          'port': '$n',
          'user': u,
        });
        if (index < 0) {
          index = next.length;
          next.add(record);
        } else {
          next[index] = record;
        }
      }
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setStringList(storage, next)) {
        throw StateError('SSH profile save failed');
      }
      if (!mounted) return;
      profiles = next;
      final secret = password.text;
      select(index);
      if (connect && mounted) {
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _SshTerminal(h, n, u, secret, prefs),
        );
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String label(String record) {
    final p = jsonDecode(record);
    return "${p['name']}  ${p['user']}@${p['host']}:${p['port']}".trim();
  }

  @override
  Widget build(BuildContext context) {
    Widget field(TextEditingController controller, String title) => TextField(
      controller: controller,
      enabled: !busy,
      obscureText: controller == password,
      autocorrect: false,
      decoration: InputDecoration(labelText: title),
    );
    return AlertDialog(
      title: Text(tr('SSH 连接', 'SSH connections')),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButton<int>(
                isExpanded: true,
                value: selected,
                onChanged: busy ? null : (v) => select(v!),
                items: [
                  DropdownMenuItem(
                    value: -1,
                    child: Text(tr('+ 添加 SSH 连接', '+ Add SSH connection')),
                  ),
                  for (var i = 0; i < profiles.length; i++)
                    DropdownMenuItem(
                      value: i,
                      child: Text(
                        label(profiles[i]),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
              field(name, tr('名称（可选）', 'Name (optional)')),
              Row(
                children: [
                  Expanded(child: field(host, tr('主机名或 IP', 'Hostname or IP'))),
                  const SizedBox(width: 16),
                  SizedBox(width: 90, child: field(port, tr('端口', 'Port'))),
                ],
              ),
              field(user, tr('用户名', 'Username')),
              field(password, tr('密码（仅本次连接使用）', 'Password (session only)')),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (selected >= 0)
          TextButton(
            onPressed: busy ? null : () => save(remove: true),
            child: const _UiLabel('删除'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const _UiLabel('关闭'),
        ),
        TextButton(
          onPressed: busy ? null : () => save(),
          child: const _UiLabel('保存'),
        ),
        FilledButton(
          onPressed: busy ? null : () => save(connect: true),
          child: Text(tr('保存并连接', 'Save and connect')),
        ),
      ],
    );
  }
}

class _SshTerminal extends StatefulWidget {
  const _SshTerminal(
    this.host,
    this.port,
    this.user,
    this.password,
    this.prefs,
  );
  final String host, user, password;
  final int port;
  final SharedPreferences prefs;
  @override
  State<_SshTerminal> createState() => _SshTerminalState();
}

class _SshTerminalState extends State<_SshTerminal> {
  final terminal = xt.Terminal(maxLines: 5000);
  ssh.SSHClient? client;
  bool connecting = true;
  String? failure;
  String get endpoint => '${widget.host}:${widget.port}';
  String tr(String zh, String en) => _english(context) ? en : zh;
  @override
  void initState() {
    super.initState();
    connect();
  }

  Future<bool> verify(String type, Uint8List bytes) async {
    if (!mounted) return false;
    final fingerprint = utf8.decode(bytes);
    final key = 'ssh.hostkey.$endpoint';
    final known = widget.prefs.getString(key);
    if (known != null) {
      if (known == fingerprint) return true;
      failure = tr(
        '主机指纹已变化，已阻止连接。请联系管理员核实。',
        'Host fingerprint changed. Connection blocked. Contact your administrator.',
      );
      return false;
    }
    final trust = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          tr('请与管理员核对主机指纹', 'Verify the fingerprint with your administrator'),
        ),
        content: SelectableText('$endpoint\n$type\n$fingerprint'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('信任并连接', 'Trust and connect')),
          ),
        ],
      ),
    );
    return trust == true &&
        mounted &&
        await widget.prefs.setString(key, fingerprint);
  }

  Future<void> connect() async {
    try {
      final socket = await ssh.SSHSocket.connect(
        widget.host,
        widget.port,
        timeout: const Duration(seconds: 10),
      );
      if (!mounted) {
        socket.destroy();
        return;
      }
      final connection = client = ssh.SSHClient(
        socket,
        username: widget.user,
        handshakeTimeout: const Duration(seconds: 90),
        authTimeout: const Duration(seconds: 20),
        onPasswordRequest: () => widget.password,
        onVerifyHostKey: verify,
      );
      final session = await connection.shell();
      if (!mounted) return;
      setState(() => connecting = false);
      terminal.onOutput = (data) => session.write(utf8.encode(data));
      terminal.onResize = (w, h, _, _) => session.resizeTerminal(w, h);
      session.resizeTerminal(terminal.viewWidth, terminal.viewHeight);
      await Future.wait([
        for (final stream in [session.stdout, session.stderr])
          const Utf8Decoder(allowMalformed: true)
              .bind(stream)
              .forEach(terminal.write),
      ], eagerError: true);
      if (mounted) terminal.write('\r\n[${tr("连接已关闭", "Disconnected")}]');
    } catch (e) {
      if (mounted) terminal.write('\r\n${failure ?? e.toString()}');
    } finally {
      if (mounted && connecting) setState(() => connecting = false);
      terminal.onOutput = null;
      terminal.onResize = null;
      client?.close();
    }
  }

  @override
  void dispose() {
    client?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Dialog(
    child: Column(
      children: [
        ListTile(
          title: Text('${widget.user}@$endpoint'),
          trailing: IconButton(
            icon: const Icon(Icons.close),
            onPressed: () => Navigator.pop(context),
          ),
        ),
        if (connecting) const LinearProgressIndicator(),
        Expanded(child: TerminalSessionView(terminal: terminal)),
      ],
    ),
  );
}
