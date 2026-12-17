part of 'main.dart';

/// A full-screen route keeps the one-shot command draft and history intact.
class TerminalPage extends StatefulWidget {
  const TerminalPage({
    super.key,
    required this.address,
    required this.createSession,
    this.onSwitch,
  });
  final String address;
  final TerminalSession Function() createSession;
  final VoidCallback? onSwitch;
  @override
  State<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends State<TerminalPage> {
  static const surface = Color(0xff101827);
  final controller = xt.TerminalController();
  final focus = FocusNode();
  final view = GlobalKey<xt.TerminalViewState>();
  xt.Terminal terminal = xt.Terminal(maxLines: 3000);
  TerminalSession? session;
  bool connected = false;
  String status = '连接中…';

  @override
  void initState() {
    super.initState();
    connect();
  }

  void connect() {
    if (session != null) return;
    controller.clearSelection();
    final current = widget.createSession();
    setState(() {
      session = current;
      terminal = xt.Terminal(maxLines: 3000);
      status = '连接中…';
    });
    // Let xterm measure the actual screen before sending the PTY hello.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && session == current) run(current);
    });
  }

  Future<void> run(TerminalSession current) async {
    bool active() => mounted && session == current;
    final cols = terminal.viewWidth, rows = terminal.viewHeight;
    try {
      final code = await current.run(
        columns: cols,
        rows: rows,
        onConnected: () {
          if (!active()) return;
          terminal.onOutput = current.input;
          terminal.onResize = (w, h, _, _) => current.resize(w, h);
          if (cols != terminal.viewWidth || rows != terminal.viewHeight) {
            current.resize(terminal.viewWidth, terminal.viewHeight);
          }
          setState(() {
            connected = true;
            status = '已连接';
          });
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (active() &&
                focus.canRequestFocus &&
                ModalRoute.of(context)?.isCurrent == true) {
              view.currentState?.requestKeyboard();
            }
          });
        },
        onOutput: (text) {
          if (active()) terminal.write(text);
        },
      );
      if (active()) end(code == null || code < 0 ? '连接已关闭' : '已退出 · 退出码 $code');
    } catch (e) {
      if (!active()) return;
      terminal.write('\r\n$e\r\n');
      end(connected ? '连接中断' : '连接失败');
    }
  }

  void release() {
    final old = session;
    session = null;
    terminal.onOutput = null;
    terminal.onResize = null;
    old?.close();
  }

  void end(String message) {
    release();
    focus.unfocus();
    setState(() {
      connected = false;
      status = message;
    });
  }

  @override
  void dispose() {
    release();
    focus.dispose();
    controller.dispose();
    super.dispose();
  }

  Future<bool> confirm(String title, String body, String label) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(label),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> disconnect({bool leave = false}) async {
    if (connected &&
        !await confirm('断开终端？', '当前终端会话将结束，正在运行的任务可能中断。', '确认断开')) {
      return;
    }
    if (!mounted) return;
    end('已断开');
    if (leave) Navigator.pop(context);
  }

  Future<void> paste() async {
    final current = session;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (!mounted || current != session || text.isEmpty) return;
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(text) &&
        !await confirm('粘贴到终端？', '剪贴板含换行或控制字符，粘贴后可能立即执行命令。', '确认粘贴')) {
      return;
    }
    if (mounted && current == session) terminal.paste(text);
  }

  Widget shortcuts() {
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    return ColoredBox(
      color: surface,
      child: Row(
        children: [
          IconButton(
            tooltip: keyboard ? '收起键盘' : '显示键盘',
            icon: Icon(
              keyboard ? Icons.keyboard_hide_outlined : Icons.keyboard_outlined,
            ),
            color: Colors.white,
            onPressed: () {
              if (keyboard) {
                focus.unfocus();
              } else {
                view.currentState?.requestKeyboard();
              }
            },
          ),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final (label, key) in const [
                    ('Ctrl+C', xt.TerminalKey.keyC),
                    ('Tab', xt.TerminalKey.tab),
                    ('Esc', xt.TerminalKey.escape),
                    ('↑', xt.TerminalKey.arrowUp),
                    ('↓', xt.TerminalKey.arrowDown),
                    ('←', xt.TerminalKey.arrowLeft),
                    ('→', xt.TerminalKey.arrowRight),
                    ('回车', xt.TerminalKey.enter),
                    ('Ctrl+D', xt.TerminalKey.keyD),
                  ])
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white,
                        minimumSize: const Size(44, 44),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: () => terminal.keyInput(
                        key,
                        ctrl: label.startsWith('Ctrl+'),
                      ),
                      child: Text(label),
                    ),
                  IconButton(
                    tooltip: '粘贴',
                    color: Colors.white,
                    onPressed: paste,
                    icon: const Icon(Icons.content_paste),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: session == null,
    onPopInvokedWithResult: (popped, _) {
      if (!popped) disconnect(leave: true);
    },
    child: Scaffold(
      backgroundColor: surface,
      appBar: AppBar(
        backgroundColor: surface,
        foregroundColor: Colors.white,
        titleSpacing: 0,
        leading: BackButton(onPressed: () => disconnect(leave: true)),
        title: InkWell(
          onTap: widget.onSwitch,
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.address,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16),
                    ),
                    Text(
                      status,
                      style: TextStyle(
                        fontSize: 12,
                        color: connected
                            ? const Color(0xff72e8c6)
                            : Colors.white70,
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.onSwitch != null)
                const Tooltip(message: '切换服务器', child: Icon(Icons.expand_more)),
            ],
          ),
        ),
        actions: [
          ListenableBuilder(
            listenable: controller,
            builder: (_, _) {
              final selection = controller.selection;
              if (selection == null) return const SizedBox.shrink();
              return IconButton(
                tooltip: '复制选区',
                onPressed: () {
                  Clipboard.setData(
                    ClipboardData(text: terminal.buffer.getText(selection)),
                  );
                  controller.clearSelection();
                },
                icon: const Icon(Icons.copy),
              );
            },
          ),
          TextButton(
            onPressed: session == null ? connect : disconnect,
            style: TextButton.styleFrom(
              foregroundColor: connected
                  ? const Color(0xffffaaa4)
                  : Colors.white,
            ),
            child: Text(
              session == null
                  ? '重新连接'
                  : connected
                  ? '断开'
                  : '取消连接',
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            if (session != null && !connected)
              const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: xt.TerminalView(
                terminal,
                key: view,
                controller: controller,
                focusNode: focus,
                readOnly: !connected,
                deleteDetection: true,
                keyboardType: TextInputType.text,
                keyboardAppearance: Brightness.dark,
                textStyle: const xt.TerminalStyle(fontSize: 13, height: 1.25),
                padding: const EdgeInsets.all(8),
              ),
            ),
            if (connected) shortcuts(),
          ],
        ),
      ),
    ),
  );
}
