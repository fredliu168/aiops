part of 'main.dart';

List<Json> recentMessages(List<Json> history) {
  int bytes = 0;
  final result = <Json>[];
  for (final m in history.reversed) {
    bytes += utf8.encode(m['text']).length;
    if (bytes > 65536 || result.length == 23) break;
    result.add(m);
  }
  if (result.isEmpty) throw const FormatException('问题超过 64 KiB，请缩短后再发送');
  if (result.last['role'] == 'assistant') result.removeLast();
  return result.reversed.toList();
}

class Console extends StatefulWidget {
  const Console({
    super.key,
    required this.api,
    required this.chat,
    this.address,
    this.onSwitch,
  });
  final ServerApi? api;
  final bool chat;
  final String? address;
  final VoidCallback? onSwitch;
  @override
  State<Console> createState() => _ConsoleState();
}

class _ConsoleState extends State<Console> {
  final input = TextEditingController();
  final inputFocus = FocusNode();
  final messages = <Json>[];
  String? cwd;
  String draft = '', error = '';
  bool busy = false;
  PlaygroundStream? connection;

  void openTerminal() {
    final api = widget.api;
    if (api == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('离线演示无法连接终端，请先连接服务器。')));
      return;
    }
    FocusScope.of(context).unfocus();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TerminalPage(
          address: widget.address ?? '服务器',
          createSession: api.openTerminal,
          onSwitch: widget.onSwitch,
        ),
      ),
    );
  }

  @override
  void dispose() {
    connection?.close();
    inputFocus.dispose();
    input.dispose();
    super.dispose();
  }

  Future<String> ask(String text) async {
    final api = widget.api;
    if (api == null) {
      return '离线示例：主机内存使用率为 62.5%，根磁盘使用率为 32%。backup 已正常退出，退出码为 0。';
    }
    final stream = connection = PlaygroundStream(api);
    final result = await stream.read(
      {
        'messages': recentMessages(messages),
        'desktop_diagnostics': true,
        'summarize': false,
      },
      (event) {
        if (!mounted || stream.stopped) return;
        setState(() {
          switch (event['type']) {
            case 'begin':
              draft = '';
            case 'delta':
              draft += event['text'] as String;
            case 'tool':
              draft = "正在查询 ${event['name'] ?? '服务器'}…";
          }
        });
      },
    );
    return result['text'];
  }

  Future<String> run(String text) async {
    if (widget.api == null) {
      return switch (text) {
        'pwd' => '/home/demo',
        'uptime' => 'up 21 days, 11:20, load average: 0.42, 0.66, 0.51',
        'df -h' => 'Filesystem  Size  Used  Avail  Use%  Mounted on\n/dev/vda1   100G   32G    68G   32%  /',
        _ => '离线演示不会执行命令。请选择下方示例。',
      };
    }
    final r = await widget.api!.call({
      'op': 'shell',
      'command': text,
      if (cwd != null) 'cwd': cwd,
    });
    cwd = r['cwd'];
    return [
      for (final field in ['stdout', 'stderr'])
        if ((r[field] ?? '') != '') (r[field] as String).trimRight(),
      r['timed_out'] == true
          ? '命令超时'
          : r['code'] == null
          ? '进程被信号终止'
          : "退出码 ${r['code']}",
    ].join('\n');
  }

  int generation = 0;
  Future<void> send() async {
    final text = input.text.trim();
    if (busy || text.isEmpty) return;
    final current = ++generation;
    FocusScope.of(context).unfocus();
    setState(() {
      error = '';
      busy = true;
      draft = '';
      input.clear();
      messages.add({'role': 'user', 'text': text});
    });
    try {
      final reply = widget.chat ? await ask(text) : await run(text);
      if (!mounted || current != generation) return;
      messages.add({'role': 'assistant', 'text': reply});
      if (messages.length > 48) messages.removeRange(0, 2);
    } catch (e) {
      if (!mounted || current != generation) return;
      error = e is TimeoutException ? '等待超时，请先核实服务器状态。' : e.toString();
      messages.removeLast();
      input.text = text;
    } finally {
      if (mounted && current == generation) {
        connection?.close();
        connection = null;
        setState(() => busy = false);
      }
    }
  }

  void stop() {
    generation++;
    connection?.close();
    setState(() {
      input.text = messages.removeLast()['text'];
      busy = false;
      draft = '';
      error = '已停止接收回复';
    });
  }

  Widget message(String text, bool user) {
    final shell = !widget.chat;
    final dark = shell || user;
    return Container(
      margin: EdgeInsets.only(
        bottom: 10,
        left: user && !shell ? 36 : 0,
        right: !user && !shell ? 16 : 0,
      ),
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: shell
            ? navy
            : user
            ? blue
            : Colors.white,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: SelectableText(
              shell && user ? '\$ $text' : text,
              style: TextStyle(
                fontFamily: shell ? 'monospace' : null,
                height: 1.5,
                color: shell && user
                    ? const Color(0xff66ebc9)
                    : dark
                    ? Colors.white
                    : navy,
              ),
            ),
          ),
          IconButton(
            tooltip: '复制',
            onPressed: () => Clipboard.setData(ClipboardData(text: text)),
            icon: Icon(
              Icons.copy,
              size: 17,
              color: dark ? Colors.white70 : Colors.blueGrey,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chat = widget.chat;
    final samples = chat ? ['检查主机负载', '查看磁盘使用情况'] : ['uptime', 'df -h', 'pwd'];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(chat ? 'Playground' : '命令行', style: heading),
              ),
              if (!chat)
                TextButton.icon(
                  onPressed: busy ? null : openTerminal,
                  icon: const Icon(Icons.terminal, size: 20),
                  label: const Text('连接终端'),
                ),
              IconButton(
                tooltip: '清空记录',
                onPressed: busy
                    ? null
                    : () => setState(() {
                        messages.clear();
                        error = '';
                        cwd = null;
                      }),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
          Text(
            chat ? '只读诊断 · 使用服务端默认模型' : cwd ?? '单次执行 · 使用服务账号权限',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          Expanded(
            child: messages.isEmpty && error.isEmpty
                ? Center(
                    child: Icon(
                      chat ? Icons.auto_awesome_outlined : Icons.terminal,
                      size: 70,
                      color: const Color(0xffbdcbe4),
                    ),
                  )
                : ListView.builder(
                    reverse: true,
                    keyboardDismissBehavior: chat
                        ? ScrollViewKeyboardDismissBehavior.onDrag
                        : ScrollViewKeyboardDismissBehavior.manual,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    itemCount: messages.length + 1,
                    itemBuilder: (_, i) {
                      if (i == 0) {
                        if (error.isNotEmpty) {
                          return Text(
                            error,
                            style: const TextStyle(color: Colors.red),
                          );
                        }
                        if (!busy) return const SizedBox.shrink();
                        return draft.isEmpty
                            ? const LinearProgressIndicator()
                            : message(draft, false);
                      }
                      final m = messages[messages.length - i];
                      return message(m['text'], m['role'] == 'user');
                    },
                  ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final s in samples)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                      label: Text(s),
                      onPressed: busy
                          ? null
                          : () {
                              input.text = s;
                            },
                    ),
                  ),
              ],
            ),
          ),
          Row(
            children: [
              Expanded(
                child: ListenableBuilder(
                  listenable: inputFocus,
                  builder: (context, _) => TextField(
                    controller: input,
                    focusNode: inputFocus,
                    onTapOutside: chat ? (_) => inputFocus.unfocus() : null,
                    enabled: !busy,
                    minLines: 1,
                    maxLines: 4,
                    autocorrect: false,
                    enableSuggestions: false,
                    keyboardType: TextInputType.multiline,
                    decoration: InputDecoration(
                      hintText: chat ? '询问服务器状态…' : '输入 Shell 命令…',
                      suffixIcon: chat && inputFocus.hasFocus
                          ? IconButton(
                              tooltip: '收起键盘',
                              onPressed: inputFocus.unfocus,
                              icon: const Icon(Icons.keyboard_hide_outlined),
                            )
                          : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: busy && chat
                    ? '停止'
                    : chat
                    ? '发送'
                    : '执行',
                onPressed: busy ? (chat ? stop : null) : send,
                icon: Icon(busy && chat ? Icons.stop : Icons.arrow_upward),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
