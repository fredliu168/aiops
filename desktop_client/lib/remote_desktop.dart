part of 'main.dart';

enum DesktopProtocol {
  rdp(3389),
  vnc(5900);

  const DesktopProtocol(this.port);
  final int port;
}

class RemoteDesktopSession extends ChangeNotifier {
  RemoteDesktopSession(this.api);
  final ServerApi api;
  BrowserProxyServer? _proxy;
  bool _closed = false;
  bool _busy = false;
  String? error;
  DesktopProtocol protocol = DesktopProtocol.rdp;
  int remote = DesktopProtocol.rdp.port;
  bool get secure => api._origin.scheme == 'https';
  String? get address => _proxy == null ? null : '127.0.0.1:${_proxy!.port}';

  Future<void> start(DesktopProtocol type, int port) async {
    if (_closed ||
        _busy ||
        !secure ||
        _proxy != null ||
        port < 1 ||
        port > 65535) {
      throw StateError('Invalid remote desktop session or port');
    }
    _busy = true;
    error = null;
    notifyListeners();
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

  Future<void> launch() async {
    final target = address;
    if (target == null) return;
    if (Platform.isWindows && protocol == DesktopProtocol.rdp) {
      await Process.start('mstsc.exe', [
        '/v:$target',
      ], mode: ProcessStartMode.detached);
      return;
    }
    final uri = '${protocol.name}://$target';
    final result = await Process.run(
      Platform.isMacOS
          ? '/usr/bin/open'
          : Platform.isWindows
          ? 'rundll32.exe'
          : 'xdg-open',
      Platform.isWindows ? ['url.dll,FileProtocolHandler', uri] : [uri],
    );
    if (result.exitCode != 0) throw StateError('Cannot open $uri');
  }

  Future<void> stop() async {
    final old = _proxy;
    _proxy = null;
    error = null;
    notifyListeners();
    await old?.close();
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
  String? message;
  @override
  void dispose() {
    port.dispose();
    super.dispose();
  }

  Future<void> connect(bool en) async {
    final session = widget.session;
    setState(() => message = null);
    if (session.address == null) {
      final number = int.tryParse(port.text.trim()) ?? 0;
      if (number < 1 || number > 65535) {
        setState(
          () =>
              message = en ? 'Enter a port from 1 to 65535.' : '端口范围为 1–65535。',
        );
        return;
      }
      try {
        await session.start(type, number);
      } catch (e) {
        if (mounted) setState(() => message = e.toString());
        return;
      }
    }
    try {
      await session.launch();
    } catch (_) {
      if (mounted) {
        setState(
          () => message = en
              ? 'Open your desktop client manually and paste the address.'
              : '无法自动打开，请手动打开远程桌面程序并粘贴地址。',
        );
      }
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
          final address = s.address;
          if (!s.secure || s._closed) {
            return Text(
              en
                  ? 'Connect to the server via HTTPS first.'
                  : '请先通过 HTTPS 连接服务器。',
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                en
                    ? 'Enable RDP or VNC on the server and sign in using your desktop client.'
                    : '请先在服务器启用 RDP 或 VNC，在本机远程桌面程序中登录。',
              ),
              const SizedBox(height: 12),
              if (address == null) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    for (final p in DesktopProtocol.values)
                      ChoiceChip(
                        label: Text(p.name.toUpperCase()),
                        selected: type == p,
                        onSelected: s._busy
                            ? null
                            : (selected) {
                                if (selected) {
                                  setState(() {
                                    type = p;
                                    port.text = p.port.toString();
                                  });
                                }
                              },
                      ),
                  ],
                ),
                TextField(
                  controller: port,
                  enabled: !s._busy,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: en ? 'Server port' : '服务器端口',
                  ),
                ),
              ] else ...[
                Text(
                  '${s.protocol.name.toUpperCase()} · 127.0.0.1:${s.remote}',
                ),
                Row(
                  children: [
                    Expanded(child: SelectableText(address)),
                    IconButton(
                      tooltip: en ? 'Copy local address' : '复制本机地址',
                      icon: const Icon(Icons.copy),
                      onPressed: () =>
                          Clipboard.setData(ClipboardData(text: address)),
                    ),
                  ],
                ),
                Text(
                  en
                      ? 'Local tunnel listening. Closing this dialog keeps it running. Stop it here after use.'
                      : '本机隧道已监听。关闭此窗口会保留隧道，用完请在此停止。',
                ),
              ],
              if (message != null) Text(message!),
              if (s.error != null) Text(s.error!),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton(
                    onPressed: s._busy ? null : () => connect(en),
                    child: Text(
                      address == null
                          ? (en ? 'Connect' : '连接')
                          : (en ? 'Open client' : '打开客户端'),
                    ),
                  ),
                  if (address != null)
                    TextButton(
                      onPressed: () {
                        setState(() => message = null);
                        unawaited(s.stop());
                      },
                      child: Text(en ? 'Stop tunnel' : '停止隧道'),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}
