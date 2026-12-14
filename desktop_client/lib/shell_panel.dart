part of 'main.dart';

class _ShellPanel extends StatefulWidget {
  const _ShellPanel({
    super.key,
    required this.api,
    required this.notify,
    this.autoConnect = false,
    this.serverAddress,
  });
  final bool autoConnect;
  final String? serverAddress;
  final ServerApi api;
  final ValueChanged<String> notify;
  @override
  State<_ShellPanel> createState() => _ShellPanelState();
}

class _ShellPanelState extends State<_ShellPanel> {
  final command = TextEditingController(), focus = FocusNode();
  String? cwd;
  double terminalFontSize = 14;
  String log = '';
  bool running = false, connecting = false;
  WebSocket? socket;
  xt.Terminal terminal = xt.Terminal(maxLines: 5000);
  int generation = 0;
  final terminalViewKey = GlobalKey<_TerminalSessionViewState>();
  @override
  void initState() {
    super.initState();
    if (widget.autoConnect) connect();
  }

  @override
  void didUpdateWidget(_ShellPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.autoConnect && !oldWidget.autoConnect) {
      connect();
      terminalViewKey.currentState?.requestKeyboard();
    }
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
  Widget build(BuildContext context) {
    const background = Color(0xFF1E1E1E);
    const foreground = Color(0xFFD8DEE9);
    const secondary = Color(0xFF979EAE);
    final connected = socket != null;
    final serverUri = Uri.tryParse(widget.serverAddress ?? '');
    final serverLabel = serverUri != null && serverUri.host.isNotEmpty
        ? '${serverUri.host}:${serverUri.port}'
        : '服务器终端';
    return ColoredBox(
      color: background,
      child: Column(
        children: [
          Container(
            height: 42,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: const BoxDecoration(
              color: Color(0xFF25262B),
              border: Border(bottom: BorderSide(color: Color(0xFF34363D))),
            ),
            child: Row(
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: connecting
                        ? const Color(0xFFE6B450)
                        : connected
                        ? const Color(0xFF7ACB91)
                        : secondary,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  connecting
                      ? '连接中…'
                      : connected
                      ? '已连接'
                      : '未连接',
                  style: const TextStyle(color: foreground, fontSize: 12),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    serverLabel,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: secondary,
                      fontSize: 11,
                      fontFamily: 'Menlo',
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '缩小字体',
                  onPressed: terminalFontSize <= 10
                      ? null
                      : () => setState(() => terminalFontSize--),
                  color: secondary,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.text_decrease, size: 17),
                ),
                IconButton(
                  tooltip: '放大字体',
                  onPressed: terminalFontSize >= 24
                      ? null
                      : () => setState(() => terminalFontSize++),
                  color: secondary,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.text_increase, size: 17),
                ),
                IconButton(
                  tooltip: '清空显示',
                  onPressed: () {
                    terminal.write('\x1b[2J\x1b[H');
                    setState(() => log = '');
                  },
                  color: secondary,
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.layers_clear_outlined, size: 17),
                ),
                const SizedBox(width: 8),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    foregroundColor: connected
                        ? const Color(0xFFEDAAAA)
                        : foreground,
                  ),
                  onPressed: connecting || running
                      ? null
                      : connected
                      ? end
                      : connect,
                  icon: Icon(
                    connected ? Icons.stop_circle_outlined : Icons.terminal,
                    size: 16,
                  ),
                  label: Text(
                    connecting
                        ? '连接中…'
                        : connected
                        ? '结束会话'
                        : '连接终端',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                if (!connected)
                  PopupMenuButton<String>(
                    enabled: !running && !connecting,
                    onSelected: run,
                    itemBuilder: (_) => [
                      for (final value in ['date', 'uname', 'whoami'])
                        PopupMenuItem(value: value, child: Text(value)),
                    ],
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        '常用命令 ▾',
                        style: TextStyle(color: secondary, fontSize: 12),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (connected)
            Expanded(
              child: TerminalSessionView(
                key: terminalViewKey,
                terminal: terminal,
                fontSize: terminalFontSize,
              ),
            )
          else ...[
            Expanded(
              child: log.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.terminal,
                            size: 36,
                            color: secondary,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            connecting ? '正在建立终端连接…' : '终端会话已断开',
                            style: const TextStyle(
                              color: foreground,
                              fontSize: 15,
                            ),
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            '连接终端以执行服务器命令',
                            style: TextStyle(color: secondary, fontSize: 12),
                          ),
                        ],
                      ),
                    )
                  : SingleChildScrollView(
                      reverse: true,
                      padding: const EdgeInsets.all(14),
                      child: _CopyableText(
                        log,
                        style: TextStyle(
                          fontFamily: 'Menlo',
                          fontSize: terminalFontSize,
                          color: foreground,
                          height: 1.4,
                        ),
                      ),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: Row(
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
                        style: const TextStyle(
                          color: foreground,
                          fontFamily: 'Menlo',
                          fontSize: 13,
                        ),
                        onSubmitted: (_) => run(),
                        decoration: InputDecoration(
                          hintText: cwd ?? '输入单次命令',
                          hintStyle: const TextStyle(color: secondary),
                          filled: true,
                          fillColor: const Color(0xFF292B31),
                          isDense: true,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: running || connecting ? null : run,
                    child: const Text(
                      '运行',
                      style: TextStyle(color: foreground),
                    ),
                  ),
                ],
              ),
            ),
          ],
          Container(
            height: 26,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: const BoxDecoration(
              color: Color(0xFF25262B),
              border: Border(top: BorderSide(color: Color(0xFF34363D))),
            ),
            child: Row(
              children: [
                const Icon(Icons.lock_outline, size: 11, color: secondary),
                const SizedBox(width: 6),
                const Text(
                  '加密终端',
                  style: TextStyle(color: secondary, fontSize: 10),
                ),
                const Spacer(),
                Text(
                  'UTF-8   ·   ${terminalFontSize.toInt()} px',
                  style: const TextStyle(color: secondary, fontSize: 10),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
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

/// The input surface is separate from the WebSocket/session lifetime.
class TerminalSessionView extends StatefulWidget {
  const TerminalSessionView({
    super.key,
    required this.terminal,
    this.fontSize = 14,
  });
  final xt.Terminal terminal;
  final double fontSize;

  @override
  State<TerminalSessionView> createState() => _TerminalSessionViewState();
}

class _TerminalSessionViewState extends State<TerminalSessionView> {
  final terminalFocus = FocusNode(debugLabel: 'terminal-input');
  final viewKey = GlobalKey<xt.TerminalViewState>();
  final scrollController = ScrollController();
  final selectionController = xt.TerminalController();

  Future<void> copySelection() async {
    final selection = selectionController.selection;
    if (selection == null) return;
    final text = widget.terminal.buffer.getText(selection);
    await Clipboard.setData(ClipboardData(text: text));
  }

  Future<void> pasteClipboard() async {
    final terminal = widget.terminal;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (mounted && widget.terminal == terminal && data?.text != null) {
      terminal.paste(data!.text!);
      requestKeyboard();
    }
  }

  KeyEventResult handleTerminalKey(FocusNode node, KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    if (event is KeyDownEvent &&
        ((keyboard.isControlPressed && keyboard.isShiftPressed) ||
            keyboard.isMetaPressed)) {
      if (event.logicalKey == LogicalKeyboardKey.keyC) {
        unawaited(copySelection());
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyV) {
        unawaited(pasteClipboard());
        return KeyEventResult.handled;
      }
    }
    return defaultTargetPlatform == TargetPlatform.windows
        ? handleWindowsKey(node, event)
        : KeyEventResult.ignored;
  }

  @override
  void initState() {
    super.initState();
    requestKeyboard();
  }

  @override
  void didUpdateWidget(TerminalSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.terminal != widget.terminal) requestKeyboard();
  }

  void requestKeyboard() {
    // The desktop activates the window on pointer-down. ExcludeFocus is only
    // removed during the next build; requesting input during the tap loses it.
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      if (!mounted || !terminalFocus.canRequestFocus) return;
      terminalFocus.requestFocus();
      viewKey.currentState?.requestKeyboard();
    });
    // Clicking an already active terminal may not schedule a build.
    binding.ensureVisualUpdate();
  }

  KeyEventResult handleWindowsKey(FocusNode _, KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    final text = event.character;
    if (event is KeyUpEvent ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed ||
        text == null ||
        text.isEmpty ||
        text.runes.any((code) => code < 0x20 || code == 0x7f)) {
      return KeyEventResult.ignored;
    }

    // xterm invokes this hook only outside active IME composition.
    widget.terminal.textInput(text);
    final scroll = scrollController.position;
    scroll.jumpTo(scroll.maxScrollExtent);
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    terminalFocus.dispose();
    scrollController.dispose();
    selectionController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => requestKeyboard(),
      child: xt.TerminalView(
        widget.terminal,
        key: viewKey,
        focusNode: terminalFocus,
        scrollController: scrollController,
        controller: selectionController,
        autofocus: true,
        keyboardType: TextInputType.text,
        onKeyEvent: handleTerminalKey,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        textStyle: xt.TerminalStyle(
          fontFamily: 'Menlo',
          fontSize: widget.fontSize,
          height: 1.4,
        ),
        onSecondaryTapUp: (details, _) async {
          final action = await showMenu<String>(
            context: context,
            position: RelativeRect.fromLTRB(
              details.globalPosition.dx,
              details.globalPosition.dy,
              0,
              0,
            ),
            items: [
              PopupMenuItem(
                value: 'copy',
                enabled: selectionController.selection != null,
                child: const Text('复制'),
              ),
              const PopupMenuItem(value: 'paste', child: Text('粘贴')),
            ],
          );
          if (!mounted) return;
          if (action == 'copy') await copySelection();
          if (action == 'paste') await pasteClipboard();
        },
      ),
    );
  }
}
