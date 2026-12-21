part of 'main.dart';

enum DesktopProtocol {
  rdp(3389),
  vnc(5900),
  mac(0);

  const DesktopProtocol(this.port);
  final int port;
  bool get native => this == mac;
}

class RemoteDesktopSession extends ChangeNotifier {
  RemoteDesktopSession(this.api);
  final ServerApi api;
  BrowserProxyServer? _proxy;
  MacDesktopClient? _native;
  bool _closed = false;
  bool _busy = false;
  String? error;
  DesktopProtocol protocol = DesktopProtocol.vnc;
  int remote = DesktopProtocol.vnc.port;
  bool get secure => api._origin.scheme == 'https';
  String? get address => _proxy == null ? null : '127.0.0.1:${_proxy!.port}';
  MacDesktopClient? get native => _native;
  bool get connected => _proxy != null || _native != null;

  Future<void> start(DesktopProtocol type, int port) async {
    if (_closed || _busy || !secure || connected) {
      throw StateError('Invalid remote desktop session or port');
    }
    if (!type.native && (port < 1 || port > 65535)) {
      throw StateError('Invalid remote desktop session or port');
    }
    _busy = true;
    error = null;
    notifyListeners();
    if (type.native) {
      try {
        final client = await MacDesktopClient.connect(api);
        if (_closed) {
          client.close();
          return;
        }
        protocol = type;
        remote = port;
        _native = client;
      } finally {
        _busy = false;
        notifyListeners();
      }
      return;
    }
    late final BrowserProxyServer proxy;
    proxy = BrowserProxyServer(
      api,
      onError: (message) {
        if (_proxy != proxy) return;
        error = message;
        notifyListeners();
      },
    );
    try {
      await proxy._listenForMapping(0, port);
      if (_closed) {
        await proxy.close();
        return;
      }
      protocol = type;
      remote = port;
      _proxy = proxy;
    } catch (_) {
      await proxy.close();
      rethrow;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    final oldProxy = _proxy;
    final oldNative = _native;
    _proxy = null;
    _native = null;
    error = null;
    notifyListeners();
    oldNative?.close();
    await oldProxy?.close();
  }

  void close() {
    _closed = true;
    unawaited(stop());
  }
}

class _DesktopDialog extends StatefulWidget {
  const _DesktopDialog(this.session);
  final RemoteDesktopSession session;
  @override
  State<_DesktopDialog> createState() => _DesktopDialogState();
}

class _DesktopDialogState extends State<_DesktopDialog> {
  late DesktopProtocol type = widget.session.protocol;
  late final port = TextEditingController(
    text: widget.session.remote.toString(),
  );
  final username = TextEditingController();
  final password = TextEditingController();
  String? message;
  @override
  void dispose() {
    username.dispose();
    password.dispose();
    port.dispose();
    super.dispose();
  }

  Future<void> connect(bool en) async {
    final session = widget.session;
    if (session._busy || session.connected) return;
    final number = type.native ? 0 : int.tryParse(port.text.trim()) ?? 0;
    if (!type.native && (number < 1 || number > 65535)) {
      setState(
        () => message = en ? 'Enter a port from 1 to 65535.' : '端口范围为 1–65535。',
      );
      return;
    }
    if (type == DesktopProtocol.rdp && username.text.trim().isEmpty) {
      setState(
        () => message = en ? 'Enter your RDP username.' : '请输入 RDP 用户名。',
      );
      return;
    }
    setState(() => message = null);
    try {
      final user = username.text.trim();
      await session.start(type, number);
      try {
        if (!mounted || !session.connected) return;
        final secret = type.native ? '' : password.text;
        password.clear();
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _DesktopViewer(session, user, secret, en),
        );
      } finally {
        await session.stop();
      }
    } catch (e) {
      if (mounted) setState(() => message = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    final s = widget.session;
    return MacDialog(
      title: Text(en ? 'Remote desktop via HTTPS' : 'HTTPS 远程桌面'),
      content: ListenableBuilder(
        listenable: s,
        builder: (context, _) {
          if (!s.secure || s._closed) {
            return Text(en ? 'Connect via HTTPS first.' : '请先通过 HTTPS 连接服务器。');
          }
          final busy = s._busy || s.connected;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                type.native
                    ? (en
                          ? 'Uses native macOS screen capture and input on the server. Screen Sharing, VNC and RDP are not required.'
                          : '由 macOS 服务端直接采集屏幕并注入键鼠事件，无需开启「屏幕共享」、VNC 或 RDP。')
                    : (en
                          ? 'Enable the selected service on the server. Passwords are not saved.'
                          : '请先在服务器启用对应的桌面服务。密码仅用于本次连接。'),
              ),
              if (type.native)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    en
                        ? 'On the Mac, allow Screen Recording and Accessibility for the program running Xingxun (System Settings → Privacy & Security), then reconnect. Requires a macOS server (14 or later).'
                        : '请在 Mac 的「系统设置 → 隐私与安全性」中为运行星巡服务的程序授予屏幕录制和辅助功能权限，然后重新连接。需要 macOS 14 及以上的服务端。',
                  ),
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final p in DesktopProtocol.values)
                    ChoiceChip(
                      label: Text(p.name.toUpperCase()),
                      selected: type == p,
                      onSelected: busy
                          ? null
                          : (selected) {
                              if (selected) {
                                setState(() {
                                  type = p;
                                  password.clear();
                                  message = null;
                                  port.text = p.native ? '' : p.port.toString();
                                });
                              }
                            },
                    ),
                ],
              ),
              if (!type.native)
                TextField(
                  controller: port,
                  enabled: !busy,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: en ? 'Server port' : '服务器端口',
                  ),
                ),
              if (type == DesktopProtocol.rdp)
                TextField(
                  controller: username,
                  enabled: !busy,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: en ? 'Username or domain\\user' : '用户名或 域名\\用户名',
                  ),
                ),
              if (!type.native)
                TextField(
                  controller: password,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enabled: !busy,
                  onSubmitted: (_) => connect(en),
                  decoration: InputDecoration(
                    labelText: type == DesktopProtocol.vnc
                        ? (en ? 'VNC password' : 'VNC 专用密码')
                        : (en ? 'RDP password' : 'RDP 登录密码'),
                    helperMaxLines: 3,
                    helperText: type == DesktopProtocol.vnc
                        ? (en
                              ? 'On Mac, use the VNC password set in Sharing. Leave blank only if authentication is disabled.'
                              : '连接 Mac 时请填写「共享」中设置的 VNC 专用密码。Mac 登录密码和星巡密钥不能代替它。仅无认证时留空。')
                        : null,
                  ),
                ),
              if (message != null) Text(message!),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: busy ? null : () => connect(en),
                child: Text(en ? 'Connect' : '连接'),
              ),
            ],
          );
        },
      ),
    );
  }
}
