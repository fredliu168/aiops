part of 'main.dart';

class _ShellPanel extends StatefulWidget {
  const _ShellPanel({
    super.key,
    required this.api,
    required this.notify,
    this.autoConnect = false,
  });
  final bool autoConnect;
  final ServerApi api;
  final ValueChanged<String> notify;
  @override
  State<_ShellPanel> createState() => _ShellPanelState();
}

class _ShellPanelState extends State<_ShellPanel> {
  final command = TextEditingController(), focus = FocusNode();
  String? cwd;
  String log = '';
  bool running = false, connecting = false;
  WebSocket? socket;
  xt.Terminal terminal = xt.Terminal(maxLines: 5000);
  int generation = 0;
  @override
  void initState() {
    super.initState();
    if (widget.autoConnect) connect();
  }

  @override
  void didUpdateWidget(_ShellPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.autoConnect && !oldWidget.autoConnect) connect();
  }

  void line(String text) {
    if (mounted) {
      setState(() {
        log += '$text\n';
        if (log.length > 200000) log = log.substring(log.length - 200000);
      });
    }
  }

  void end() {
    generation++;
    socket?.close();
    socket = null;
    if (mounted) setState(() => connecting = false);
  }

  @override
  void dispose() {
    generation++;
    socket?.close();
    command.dispose();
    focus.dispose();
    super.dispose();
  }

  Future<void> run([String? preset]) async {
    final text = (preset ?? command.text).trim();
    if (text.isEmpty || running) return;
    setState(() => running = true);
    command.clear();
    line('${cwd ?? "shell"} \$ $text');
    try {
      final result = await widget.api.call({
        'op': 'shell',
        'command': text,
        if (cwd != null) 'cwd': cwd,
      });
      if (!mounted) return;
      cwd = result['cwd'];
      for (final k in ['stdout', 'stderr']) {
        final v = result[k];
        if (v is String && v.isNotEmpty) line(v.trimRight());
      }
      line(
        result['timed_out'] == true
            ? '命令超时，进程已终止'
            : result['code'] == null
            ? '进程被信号终止'
            : '退出码 ${result["code"]}',
      );
    } catch (e) {
      line('$e');
    } finally {
      if (mounted) {
        setState(() => running = false);
        focus.requestFocus();
      }
    }
  }

  Future<void> complete() async {
    final initial = command.value;
    final pos = initial.selection.extentOffset;
    if (pos < 0) return;
    final prefix = initial.text.substring(0, pos);
    try {
      final r = await widget.api.call({
        'op': 'complete',
        'line': prefix,
        if (cwd != null) 'cwd': cwd,
      });
      if (!mounted || command.value != initial) return;
      final matches = (r['matches'] as List).cast<String>();
      if (matches.isEmpty) return;
      var common = matches.first;
      for (final m in matches.skip(1)) {
        while (!m.startsWith(common)) {
          common = common.substring(0, common.length - 1);
        }
      }
      if (matches.length > 1) line('补全：${matches.take(40).join("  ")}');
      if (common.isEmpty) return;
      if (matches.length == 1 && !common.endsWith('/')) common += ' ';
      final start = pos - (r['token'] as String).length;
      command.value = TextEditingValue(
        text: initial.text.replaceRange(start, pos, common),
        selection: TextSelection.collapsed(offset: start + common.length),
      );
    } catch (e) {
      line('$e');
    }
  }

  Future<void> connect() async {
    if (connecting || socket != null) return;
    final id = ++generation, api = widget.api;
    setState(() => connecting = true);
    bool active() => mounted && generation == id;
    try {
      final ticket = await api.call({'op': 'terminal'});
      final salt = ServerApi._decodeHex(ticket['salt']);
      Future<SecretKey> derive(String direction) =>
          Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
            secretKey: SecretKey(api._secret),
            nonce: salt,
            info: utf8.encode('api-ssh/v1/term/$direction'),
          );
      final out = await derive('c2s'), incoming = await derive('s2c');
      if (!active()) return;
      final uri = api._origin.replace(
        scheme: api._origin.scheme == 'https' ? 'wss' : 'ws',
        path: '/v1/term',
        queryParameters: {'s': ticket['session'] as String},
      );
      final ws = await WebSocket.connect(
        uri.toString(),
        customClient: api._http,
      );
      if (!active()) {
        await ws.close();
        return;
      }
      final term = xt.Terminal(maxLines: 5000);
      final aes = AesGcm.with256bits();
      var sent = 0, received = 0;
      var queue = Future<void>.value();
      Uint8List nonce(int seq) =>
          (ByteData(12)..setUint64(4, seq)).buffer.asUint8List();
      void send(List<int> bytes) {
        queue = queue
            .then((_) async {
              if (!active()) return;
              final iv = nonce(sent++);
              final box = await aes.encrypt(bytes, secretKey: out, nonce: iv);
              if (active()) {
                ws.add(
                  Uint8List.fromList([
                    ...iv,
                    ...box.cipherText,
                    ...box.mac.bytes,
                  ]),
                );
              }
            })
            .catchError((Object e) {
              if (active()) {
                line('终端发送失败：$e');
                end();
              }
            });
      }

      void resize(int type, int w, int h) => send(
        (ByteData(5)
              ..setUint8(0, type)
              ..setUint16(1, w.clamp(1, 65535))
              ..setUint16(3, h.clamp(1, 65535)))
            .buffer
            .asUint8List(),
      );
      term.onOutput = (s) {
        final bytes = utf8.encode(s);
        for (var i = 0; i < bytes.length; i += 8192) {
          send([1, ...bytes.sublist(i, min(i + 8192, bytes.length))]);
        }
      };
      term.onResize = (w, h, _, _) => resize(2, w, h);
      setState(() {
        socket = ws;
        terminal = term;
        connecting = false;
      });
      resize(0, term.viewWidth, term.viewHeight);
      final decoder = const Utf8Decoder(allowMalformed: true)
          .startChunkedConversion(
            StringConversionSink.fromStringSink(_TerminalSink(term)),
          );
      try {
        await for (final frame in ws) {
          if (!active()) break;
          if (frame is! List<int> || frame.length < 29) {
            throw const FormatException('终端帧无效');
          }
          final iv = nonce(received++);
          for (var i = 0; i < 12; i++) {
            if (iv[i] != frame[i]) throw const FormatException('终端帧序号错误');
          }
          final plain = await aes.decrypt(
            SecretBox(
              frame.sublist(12, frame.length - 16),
              nonce: iv,
              mac: Mac(frame.sublist(frame.length - 16)),
            ),
            secretKey: incoming,
          );
          if (!active()) break;
          if (plain.first == 1) {
            decoder.add(plain.sublist(1));
          } else if (plain.first == 2) {
            line(
              '会话结束，退出码 ${ByteData.sublistView(Uint8List.fromList(plain)).getInt32(1)}',
            );
            break;
          } else if (plain.first == 3) {
            throw StateError(
              utf8.decode(plain.sublist(1), allowMalformed: true),
            );
          }
        }
      } finally {
        decoder.close();
      }
    } catch (e) {
      if (active()) line('终端连接错误：$e');
    } finally {
      if (active()) {
        end();
        line('终端连接已关闭');
      }
    }
  }

  @override
  Widget build(BuildContext context) => Card(
    child: Column(
      children: [
        Row(
          children: [
            TextButton.icon(
              onPressed: connecting || running
                  ? null
                  : socket == null
                  ? connect
                  : end,
              icon: Icon(socket == null ? Icons.terminal : Icons.stop),
              label: Text(
                connecting
                    ? '连接中…'
                    : socket == null
                    ? '连接终端'
                    : '结束会话',
              ),
            ),
            if (socket == null)
              PopupMenuButton<String>(
                enabled: !running && !connecting,
                onSelected: run,
                itemBuilder: (_) => [
                  for (final s in ['date', 'uname', 'whoami'])
                    PopupMenuItem(value: s, child: Text(s)),
                ],
                child: const _UiLabel('常用命令 ▾'),
              ),
          ],
        ),
        if (socket != null)
          Expanded(
            child: xt.TerminalView(
              terminal,
              autofocus: true,
              onSecondaryTapUp: (_, _) async {
                final current = socket;
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (mounted && socket == current && data?.text != null) {
                  terminal.paste(data!.text!);
                }
              },
            ),
          )
        else ...[
          Expanded(
            child: SingleChildScrollView(
              reverse: true,
              padding: const EdgeInsets.all(12),
              // 输出每条命令都会变：用普通 Text 加复制按钮，避免 AX 桥崩溃。
              child: _CopyableText(
                log,
                style: const TextStyle(fontFamily: 'monospace'),
              ),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.tab): complete,
                  },
                  child: TextField(
                    controller: command,
                    focusNode: focus,
                    enabled: !running && !connecting,
                    onSubmitted: (_) => run(),
                    decoration: InputDecoration(labelText: cwd ?? '单次命令'),
                  ),
                ),
              ),
              TextButton(
                onPressed: running || connecting ? null : run,
                child: const _UiLabel('运行'),
              ),
            ],
          ),
        ],
      ],
    ),
  );
}

class _TerminalSink implements StringSink {
  _TerminalSink(this.terminal);
  final xt.Terminal terminal;
  @override
  void write(Object? value) => terminal.write('$value');
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));
  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));
  @override
  void writeln([Object? value = '']) => write('$value\n');
}
