part of 'main.dart';

typedef _Json = Map<String, dynamic>;

// A separate connection lets Stop interrupt a stalled stream without closing
// concurrent file operations or the server session.
class PlaygroundStream {
  PlaygroundStream(ServerApi api) : api = ServerApi._(api.profile, api._secret);
  final ServerApi api;
  bool stopped = false;
  void close() {
    stopped = true;
    api.close();
  }

  Future<Map<String, dynamic>> read(
    Map<String, dynamic> body,
    void Function(Map<String, dynamic>) update,
  ) async {
    final challenge =
        (await api._request('/v1/challenge'))['challenge'] as String;
    final cipher = AesGcm.with256bits();
    final box = await cipher.encrypt(
      utf8.encode(jsonEncode(body)),
      secretKey: await api._derive(challenge, 'request'),
    );
    final key = await api._derive(challenge, 'response');
    final req = await api._http.postUrl(api._origin.resolve('/v1/playground'));
    req.followRedirects = false;
    req.headers.contentType = ContentType.json;
    req.add(
      utf8.encode(
        jsonEncode({
          'challenge': challenge,
          'iv': base64Encode(box.nonce),
          'data': base64Encode([...box.cipherText, ...box.mac.bytes]),
        }),
      ),
    );
    final res = await req.close();
    if (res.statusCode != 200) {
      throw HttpException('Playground 请求失败（HTTP ${res.statusCode}）');
    }
    var sequence = 0;
    _Json? done;
    await for (final line
        in res.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.isEmpty) continue;
      final frame = jsonDecode(line);
      final nonce = ByteData(12)..setUint64(4, sequence++);
      if (done != null ||
          frame['challenge'] != challenge ||
          frame['iv'] != base64Encode(nonce.buffer.asUint8List())) {
        throw const FormatException('回复帧序号或认证标识错误');
      }
      final bytes = base64Decode(frame['data']);
      if (bytes.length < 16) throw const FormatException("回复帧密文长度错误");
      final plain = await cipher.decrypt(
        SecretBox(
          bytes.sublist(0, bytes.length - 16),
          nonce: nonce.buffer.asUint8List(),
          mac: Mac(bytes.sublist(bytes.length - 16)),
        ),
        secretKey: key,
      );
      final event = jsonDecode(utf8.decode(plain)) as _Json;
      if (event['type'] == 'error') {
        throw StateError(event['message'] ?? '模型调用失败');
      }
      update(event);
      if (event['type'] == 'done') done = event;
    }
    if (done == null || done['text'] is! String) {
      throw const FormatException('回复传输中断');
    }
    return done;
  }
}

class _CodeBlock extends MarkdownElementBuilder {
  _CodeBlock(this.execute);
  final ValueChanged<String>? execute;
  @override
  Widget visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final code = element.textContent.trimRight();
    final child = element.children?.firstOrNull;
    final shell =
        child is md.Element &&
        [
          'language-sh',
          'language-bash',
          'language-shell',
          'language-zsh',
        ].contains(child.attributes['class']);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xff1e293b),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (shell)
                TextButton.icon(
                  onPressed: execute == null ? null : () => execute!(code),
                  icon: const Icon(Icons.play_arrow, color: Colors.white),
                  label: const _UiLabel(
                    '执行命令',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              IconButton(
                tooltip: _ui(context,'复制代码'),
                icon: const Icon(Icons.copy, size: 16, color: Colors.white),
                onPressed: () => Clipboard.setData(ClipboardData(text: code)),
              ),
            ],
          ),
          SelectionArea(
            child: Text(
              code,
              style: const TextStyle(
                color: Colors.white,
                fontFamily: 'monospace',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class PiProgress extends StatefulWidget {
  const PiProgress({super.key, required this.entries, required this.active});
  final Iterable<dynamic> entries;
  final bool active;
  @override
  State<PiProgress> createState() => _PiProgressState();
}

class _PiProgressState extends State<PiProgress> {
  late bool expanded = widget.active;

  @override
  void didUpdateWidget(PiProgress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) expanded = widget.active;
  }

  Widget _entry(dynamic entry) {
    final text = entry['text'].toString().trimRight();
    final thinking = entry['kind'] == 'thinking';
    final split = text.indexOf('\n');
    final name = split < 0 ? text : text.substring(0, split);
    final detail = split < 0 ? '' : text.substring(split + 1);
    final failed = !thinking && name.contains('失败');
    final complete = !thinking && name.contains('完成');
    final accent = thinking
        ? const Color(0xff616aa3)
        : failed
        ? const Color(0xffa33c36)
        : complete
        ? const Color(0xff287461)
        : const Color(0xff315a85);
    final icon = thinking
        ? Icons.chat_bubble_outline
        : failed
        ? Icons.error_outline
        : complete
        ? Icons.check_circle_outline
        : Icons.terminal;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2, right: 9),
            child: Icon(icon, size: 15, color: accent),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  thinking ? text : name,
                  style: TextStyle(
                    color: thinking ? muted : accent,
                    fontSize: 13,
                    height: 1.55,
                    fontWeight: thinking ? FontWeight.normal : FontWeight.w600,
                  ),
                ),
                if (!thinking && detail.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 5),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: const Color(0xffe1e7ed)),
                    ),
                    constraints: const BoxConstraints(maxHeight: 210),
                    child: SingleChildScrollView(
                      primary: false,
                      child: Text(
                        detail,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.5,
                          color: ink,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: const BorderSide(color: Color(0xffdce4ec)),
    );
    // The worker emits wrapper events around each run_command. Its inner
    // diagnostic events already show the command and its outcome.
    final visible = widget.entries.where(
      (e) =>
          e['kind'] != 'tool' ||
          !const {'run_command', 'run_command · 完成'}.contains(e['text']),
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Material(
            color: const Color(0xfff7f9fc),
            shape: shape,
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  button: true,
                  expanded: expanded,
                  child: InkWell(
                    onTap: () => setState(() => expanded = !expanded),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            widget.active ? Icons.auto_awesome : Icons.history,
                            size: 16,
                            color: const Color(0xff616aa3),
                          ),
                          const SizedBox(width: 7),
                          Flexible(
                            child: Text(
                              widget.active ? 'Pi 正在思考与执行…' : '思考与执行过程',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: ink,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            expanded ? Icons.expand_less : Icons.expand_more,
                            size: 16,
                            color: muted,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (expanded)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: SingleChildScrollView(
                      primary: false,
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Divider(height: 1),
                          if (visible.isEmpty)
                            const Padding(
                              padding: EdgeInsets.only(top: 8),
                              child: _UiLabel('等待智能体返回进度…'),
                            ),
                          for (final e in visible) _entry(e),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class PlaygroundPanel extends StatefulWidget {
  const PlaygroundPanel({super.key, required this.api, required this.notify});
  final ServerApi api;
  final ValueChanged<String> notify;
  @override
  State<PlaygroundPanel> createState() => _PlaygroundPanelState();
}

class _PlaygroundPanelState extends State<PlaygroundPanel> {
  final prompt = TextEditingController(), scroll = ScrollController();
  final composerFocus = FocusNode();
  KeyEventResult handleSubmitKey(KeyEvent event) {
    if (!composerFocus.hasPrimaryFocus ||
        ModalRoute.of(context)?.isCurrent == false ||
        (event.logicalKey != LogicalKeyboardKey.enter &&
            event.logicalKey != LogicalKeyboardKey.numpadEnter) ||
        HardwareKeyboard.instance.isShiftPressed ||
        !prompt.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent && !busy) run(generate);
    return KeyEventResult.handled;
  }

  final files = GlobalKey<_FilesPanelState>();
  final turns = <_Json>[];
  final sources = Set<_Json>.identity();
  _Json? hoveredTurn;
  _Json? focusedTurn;
  double treeWidth = 280;
  bool showHistory = false, mobileTree = false;
  List<_Json> sessions = [];
  String? pendingQuestion;
  bool presentingProgress = false, answering = false;
  _Json config = {};
  String model = '', id = '', title = '', status = '', draft = '';
  List<_Json> process = [];
  bool busy = false, showFiles = true, follow = true;
  PlaygroundStream? stream;
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(handleSubmitKey);
    run(loadConfig);
  }

  @override
  void dispose() {
    stream?.close();
    FocusManager.instance.removeEarlyKeyEventHandler(handleSubmitKey);
    composerFocus.dispose();
    prompt.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<dynamic> call(String op, [_Json data = const {}]) =>
      widget.api.call({'op': 'playground_$op', ...data});
  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      status = '';
    });
    try {
      await action();
    } catch (e) {
      if (mounted) {
        setState(
          () => status = stream?.stopped == true
              ? '已停止'
              : e.toString().replaceFirst('Bad state: ', ''),
        );
      }
    } finally {
      stream?.close();
      stream = null;
      if (mounted) {
        setState(() {
          busy = false;
          draft = '';
          process = [];
          if (pendingQuestion != null) {
            turns.add({'role': 'user', 'text': pendingQuestion});
          }
          pendingQuestion = null;
          presentingProgress = false;
        });
      }
    }
  }

  Future<void> loadConfig() async {
    final data = await call('config');
    if (mounted) {
      setState(() {
        config = data;
        model = data['model'] ?? '';
      });
    }
  }

  Future<bool> confirm(String label) async =>
      await showMacDialog<bool>(
        context: context,
        builder: (ctx) => MacDialog(
          title: Text(label),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const _UiLabel('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const _UiLabel('确定'),
            ),
          ],
        ),
      ) ??
      false;
  void clear() {
    turns.clear();
    sources.clear();
    id = '';
    title = '';
    prompt.clear();
    draft = '';
    status = '';
  }

  Future<void> save() async {
    if (id.isEmpty) {
      id =
          's${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 30)}';
      title = String.fromCharCodes(
        (turns.first['text'] as String).runes.take(60),
      );
    }
    try {
      await call('save_session', {
        'id': id,
        'title': title,
        'messages': turns.skip(max(0, turns.length - 24)).toList(),
      });
      if (mounted && showHistory) {
        final rows = (await call('sessions') as List).cast<_Json>();
        if (mounted) setState(() => sessions = rows.toList());
      }
    } catch (e) {
      throw StateError('历史会话保存失败：$e');
    }
  }

  Future<void> history() async {
    if (showHistory) {
      setState(() => showHistory = false);
      return;
    }
    final rows = (await call('sessions') as List).cast<_Json>().toList();
    if (mounted) {
      setState(() {
        sessions = rows;
        showHistory = true;
      });
    }
  }

  Future<void> openHistory(String selected) async {
    final row = await call('session', {'id': selected});
    if (mounted) {
      setState(() {
        clear();
        id = selected;
        showHistory = false;
        title = row['title'];
        turns.addAll((row['messages'] as List).cast<_Json>());
      });
    }
    latest();
  }

  bool awayFromBottom = false;
  void syncScrollButton(ScrollMetrics metrics) {
    final away = metrics.extentAfter > 1;
    if (away != awayFromBottom) setState(() => awayFromBottom = away);
  }

  void latest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> settings() async {
    await showMacDialog(
      context: context,
      builder: (_) => _ModelSettings(config: config, api: widget.api),
    );
    if (mounted) await loadConfig();
  }

  Future<void> generate([int? retry]) async {
    final text = prompt.text.trim();
    if (retry == null && text.isEmpty) return;
    if (retry == null && await directoryCommand(text)) return;
    if (model.isEmpty) {
      await settings();
      return;
    }
    final history = [...turns.take(retry ?? turns.length)];
    if (retry != null && (history.isEmpty || history.last['role'] != 'user')) {
      throw StateError('这条回复前没有可重试的提问');
    }
    if (retry == null) {
      history.add({
        'role': 'user',
        'text': text,
        'meta': {
          'completed': DateTime.now().millisecondsSinceEpoch,
          'elapsed': 0,
        },
      });
    }
    final connection = stream = PlaygroundStream(widget.api);
    Future<_Json> request(
      List<_Json> items,
      bool summary,
      void Function(_Json) update,
    ) => connection.read({
      'model': model,
      'messages': [
        for (final m in items) {'role': m['role'], 'text': m['text']},
      ],
      'summarize': summary || config['desktopDiagnostics'] != true,
      'desktop_diagnostics': !summary && config['desktopDiagnostics'] == true,
    }, update);
    setState(() {
      if (retry == null) {
        pendingQuestion = text;
        prompt.clear();
      }
      presentingProgress = true;
      answering = false;
      status = '正在处理…';
      follow = true;
    });
    if (history.length > 20 ||
        utf8.encode(history.map((m) => m['text']).join()).length > 48000) {
      setState(() => status = '正在压缩历史对话…');
      final old = history
          .take(max(1, history.length - (history.length > 12 ? 10 : 2)))
          .toList();
      if (history.length > 1) {
        final summary = await request(
          [
            {
              'role': 'user',
              'text':
                  '请总结以下对话，保留目标、文件路径和未完成事项。\n${jsonEncode(old.map((m) => [m['role'], m['text']]).toList())}',
            },
          ],
          true,
          (_) {},
        );
        history.replaceRange(0, old.length, [
          {'role': 'assistant', 'text': '历史对话摘要\n${summary['text']}'},
        ]);
      }
    }
    final result = await request(history, false, (event) {
      if (!mounted || connection.stopped) return;
      setState(() {
        switch (event['type']) {
          case 'begin':
            answering = false;
            draft = '';
            break;
          case 'delta':
            if ((event['text'] ?? '').isEmpty) break;
            answering = true;
            draft += event['text'] ?? '';
            status = '正在回复…';
            break;
          case 'thinking':
            answering = false;
            if (process.isEmpty || process.last['kind'] != 'thinking') {
              process.add({'kind': 'thinking', 'text': ''});
            }
            process.last['text'] += event['text'] ?? '';
            break;
          case 'tool':
            answering = false;
            if (event['command'] is String) {
              process.add({'kind': 'command', 'text': event['command']});
              break;
            }
            process.add({
              'kind': 'tool',
              'text': [
                event['name'],
                event['detail'],
              ].whereType<String>().join('\n'),
            });
            status = event['name'] ?? '正在查询';
            if (event['directory'] is String) syncDirectory(event['directory']);
        }
      });
      if (follow) latest();
    });
    if (!mounted || connection.stopped) return;
    final reply = {
      'role': 'assistant',
      'text': result['text'],
      'meta': {...?result['meta'] as Map?, 'process': process},
    };
    setState(() {
      if (retry != null) {
        turns[retry] = reply;
      } else {
        turns
          ..clear()
          ..addAll(history)
          ..add(reply);
      }
      presentingProgress = false;
      pendingQuestion = null;
      draft = '';
      process = [];
      status = '';
    });
    latest();
    await save();
  }

  String normalized(String raw, String base) {
    final parts = raw.startsWith('/') || raw == '~' || raw.startsWith('~/')
        ? <String>[]
        : base.split('/').where((p) => p.isNotEmpty).toList();
    for (final p in raw.split('/')) {
      if (p == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else if (!['', '.', '~'].contains(p)) {
        parts.add(p);
      }
    }
    return parts.join('/');
  }

  void syncDirectory(String path) {
    setState(() {
      showFiles = true;
      mobileTree = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final f = files.currentState;
      if (f != null) f.openDirectory(normalized(path, ''));
    });
  }

  Future<bool> directoryCommand(String text) async {
    final match = RegExp(r'^(?:cd\s+|切换到|进入目录|打开目录|定位到)(.+)$').firstMatch(text);
    final parent = RegExp(r'^(返回|回到|切换到)上一级(目录)?$').hasMatch(text);
    if (match == null && !parent) return false;
    setState(() {
      pendingQuestion = text;
      prompt.clear();
    });
    var raw = parent ? '..' : match!.group(1)!.trim();
    // A trailing Chinese noun describes the target. Quoted names stay literal.
    raw = raw.replaceFirst(RegExp(r'\s+目录$'), '').trimRight();
    if (raw.length >= 2 &&
        ['"', "'", String.fromCharCode(96)].contains(raw[0]) &&
        raw.endsWith(raw[0])) {
      raw = raw.substring(1, raw.length - 1);
    }
    var dir = normalized(
      ['根目录', '主目录'].contains(raw) ? '/' : raw,
      files.currentState?.path ?? '',
    );
    final candidates = <String>{dir};
    if (raw.toLowerCase() == 'nginx') candidates.add('etc/nginx');
    for (final candidate in candidates) {
      try {
        await widget.api.call({
          'op': 'home',
          'path': candidate.isEmpty ? '.' : candidate,
          'hide_hidden': true,
        });
        dir = candidate;
        break;
      } on StateError catch (error) {
        if (!error.message.contains('(os error 2)')) rethrow;
        if (candidate == candidates.last) {
          throw StateError(
            '找不到目录，已检查 ${candidates.map((path) => '/$path').join('、')}',
          );
        }
      }
    }
    if (!mounted) return true;
    syncDirectory(dir);
    setState(() {
      turns.addAll([
        {'role': 'user', 'text': text},
        {'role': 'assistant', 'text': '目录树已切换到 /$dir'},
      ]);
      pendingQuestion = null;
    });
    latest();
    await save();
    return true;
  }

  void insert(String value) {
    final selection = prompt.selection;
    final start = selection.isValid ? selection.start : prompt.text.length;
    final end = selection.isValid ? selection.end : start;
    final text = prompt.text.replaceRange(start, end, value);
    if (text.length > 8000) {
      widget.notify('管理请求超过 8000 字符');
      return;
    }
    prompt.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: start + value.length),
    );
  }

  void insertPath(String relative) {
    if (!busy) insert(' ${jsonEncode('~/$relative')} ');
  }

  Future<void> attach(Iterable<String> paths) async {
    final panel = files.currentState;
    if (panel == null || panel.busy) throw StateError('目录正在加载，请稍后重试');
    if (panel.relative == null) throw StateError('请切换到可写工作目录后添加附件');
    final base = panel.relative!, folder = panel.path;
    await panel.run(() async {
      for (final path in paths) {
        if (!mounted) return;
        await panel.upload(path, base);
        if (!mounted) return;
        final relative = panel.join(folder, panel.basename(path));
        insert(
          '\n已上传附件，服务器路径 ${jsonEncode(panel.join(panel.home, relative))}，文件工具路径 ${jsonEncode(relative)}。\n',
        );
      }
      await panel.navigate(folder);
    });
  }

  Future<void> pasteImage({bool textFallback = false}) async {
    final bytes = await Pasteboard.image;
    if (bytes == null) {
      if (textFallback) {
        final text = await Clipboard.getData('text/plain');
        if (mounted && text?.text != null) insert(text!.text!);
      } else {
        throw StateError('剪贴板中没有图片');
      }
      return;
    }
    final dir = await Directory.systemTemp.createTemp('playground-');
    try {
      final ext = bytes.length > 2 && bytes[0] == 255 && bytes[1] == 216
          ? 'jpg'
          : 'png';
      final image = File(
        '${dir.path}/粘贴图片-${DateTime.now().microsecondsSinceEpoch}.$ext',
      );
      await image.writeAsBytes(bytes);
      if (mounted) await attach([image.path]);
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<void> editReply(_Json message) async {
    String text = message['text'];
    final next = await showMacDialog<String>(
      context: context,
      builder: (ctx) => MacDialog(
        title: const _UiLabel('编辑回复原文'),
        content: SizedBox(
          width: 580,
          child: TextFormField(
            initialValue: text,
            minLines: 4,
            maxLines: 12,
            onChanged: (v) => text = v,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (text.trim().isNotEmpty) Navigator.pop(ctx, text.trim());
            },
            child: const _UiLabel('保存'),
          ),
        ],
      ),
    );
    if (next != null && mounted) {
      setState(() => message['text'] = next);
      await save();
    }
  }

  Future<void> executeCommand(_Json message, String command) async {
    setState(() => status = '正在执行命令…');
    String output;
    try {
      final result = await widget.api.call({'op': 'shell', 'command': command});
      output = [
        if (result['timed_out'] == true)
          '命令超时'
        else
          '退出码 ${result['code'] ?? '未知'}',
        for (final k in ['stdout', 'stderr'])
          if ((result[k] ?? '').toString().isNotEmpty)
            '${k == 'stdout' ? '标准输出' : '标准错误'}\n${result[k]}',
      ].join('\n');
    } catch (error) {
      output = '执行请求失败：$error';
    }
    if (!mounted) return;
    final excerpt = String.fromCharCodes(output.runes.take(8000));
    final meta = message['meta'] ??= <String, dynamic>{
      'completed': DateTime.now().millisecondsSinceEpoch,
      'elapsed': 0,
    };
    setState(() {
      (meta['process'] ??= []).add({
        'kind': 'result',
        'text':
            '\$ $command\n$excerpt${excerpt.length < output.length ? '\n（输出已截断）' : ''}',
      });
      status = '';
    });
    await save();
  }

  Widget commandEntry(_Json message, dynamic entry) => Container(
    margin: const EdgeInsets.symmetric(vertical: 5),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: const Color(0xfff7f9fc),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectionArea(
          child: Text(
            entry['text'],
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          ),
        ),
        if (entry['kind'] == 'command')
          TextButton.icon(
            onPressed: busy
                ? null
                : () => run(() => executeCommand(message, entry['text'])),
            icon: const Icon(Icons.play_arrow, size: 18),
            label: const _UiLabel('执行命令'),
          ),
      ],
    ),
  );
  Widget turn(_Json message, int index) {
    final assistant = message['role'] == 'assistant';
    final meta = message['meta'] as Map? ?? {};
    final entries = (meta['process'] as List? ?? []);
    final trace = entries
        .where((e) => !['command', 'result'].contains(e['kind']))
        .toList();
    final actions = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        IconButton(
          tooltip: _ui(context,'复制'),
          icon: const Icon(Icons.copy, size: 16),
          onPressed: () =>
              Clipboard.setData(ClipboardData(text: message['text'])),
        ),
        if (assistant)
          PopupMenuButton<String>(
            tooltip: _ui(context,'回复选项'),
            onSelected: (v) {
              if (v == 'source') {
                setState(() {
                  if (!sources.remove(message)) sources.add(message);
                });
              } else {
                run(() => editReply(message));
              }
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'source',
                child: _UiLabel('切换 Markdown 原文'),
              ),
              PopupMenuItem(
                value: 'edit',
                enabled: !busy,
                child: const _UiLabel('编辑回复'),
              ),
            ],
          ),
        if (assistant)
          IconButton(
            tooltip: _ui(context,'重新生成'),
            icon: const Icon(Icons.refresh, size: 18),
            onPressed: busy ? null : () => run(() => generate(index)),
          ),
        IconButton(
          tooltip: _ui(context,'删除消息'),
          icon: const Icon(Icons.delete_outline, size: 18),
          onPressed: busy
              ? null
              : () => run(() async {
                  if (await confirm('删除这条消息？') && mounted) {
                    setState(() => turns.removeAt(index));
                    await save();
                  }
                }),
        ),
      ],
    );
    final showTools =
        identical(message, hoveredTurn) || identical(message, focusedTurn);
    return MouseRegion(
      onEnter: (_) => setState(() => hoveredTurn = message),
      onExit: (_) {
        if (identical(hoveredTurn, message)) setState(() => hoveredTurn = null);
      },
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (v) {
          if (mounted) setState(() => focusedTurn = v ? message : null);
        },
        child: Align(
          alignment: assistant ? Alignment.centerLeft : Alignment.centerRight,
          child: FractionallySizedBox(
            widthFactor: .9,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Column(
                crossAxisAlignment: assistant
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.end,
                children: [
                  if (trace.isNotEmpty)
                    PiProgress(
                      key: ObjectKey(message),
                      entries: trace,
                      active: false,
                    ),
                  if (assistant && !sources.contains(message))
                    SelectionArea(
                      child: MarkdownBody(
                        data: message['text'],
                        builders: {
                          'pre': _CodeBlock(
                            busy
                                ? null
                                : (code) =>
                                      run(() => executeCommand(message, code)),
                          ),
                        },
                        selectable: false,
                        imageBuilder: (uri, title, alt) =>
                            Text(alt ?? uri.toString()),
                      ),
                    )
                  else
                    Container(
                      padding: const EdgeInsets.symmetric(
                        vertical: 14,
                        horizontal: 18,
                      ),
                      decoration: BoxDecoration(
                        color: assistant
                            ? Colors.transparent
                            : const Color(0xffedf2ff),
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(16),
                          topRight: Radius.circular(16),
                          bottomLeft: Radius.circular(16),
                          bottomRight: Radius.circular(4),
                        ),
                      ),
                      child: SelectionArea(child: Text(message['text'])),
                    ),
                  for (final e in entries.where(
                    (e) => ['command', 'result'].contains(e['kind']),
                  ))
                    commandEntry(message, e),
                  if (assistant) const Divider(color: Color(0xffedf1f8)),
                  if (meta['completed'] != null)
                    Opacity(
                      opacity: showTools ? 1 : 0,
                      child: Text(
                        [
                          DateTime.fromMillisecondsSinceEpoch(meta['completed'])
                              .toLocal()
                              .toString()
                              .split('.')
                              .first,
                          if (assistant)
                            '${(meta['elapsed'] / 1000).toStringAsFixed(1)} 秒',
                          if (meta['input'] != null)
                            '输入 ${meta['input']} · 输出 ${meta['output']} tokens',
                        ].join(' · '),
                        style: const TextStyle(fontSize: 12, color: muted),
                      ),
                    ),
                  IgnorePointer(
                    ignoring: !showTools,
                    child: Opacity(opacity: showTools ? 1 : 0, child: actions),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final models = (config['models'] as List? ?? []).cast<String>();
    Widget tool(
      String label,
      IconData icon,
      VoidCallback? tap, {
      bool active = false,
    }) => IconButton.outlined(
      tooltip: _ui(context,label),
      onPressed: tap,
      icon: Icon(icon, size: 18),
      style: IconButton.styleFrom(
        fixedSize: const Size(36, 36),
        minimumSize: const Size(36, 36),
        padding: EdgeInsets.zero,
        backgroundColor: active ? const Color(0xffedf1ff) : Colors.white,
        side: const BorderSide(color: Color(0xffced9e7)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
    final chat = Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 12),
          child: Row(
            children: [
              tool(
                '历史会话',
                Icons.history,
                busy ? null : () => run(history),
                active: showHistory,
              ),
              const SizedBox(width: 6),
              tool(
                '新对话',
                Icons.add_comment_outlined,
                busy ? null : () => setState(clear),
              ),
              const SizedBox(width: 6),
              tool(
                '服务器目录',
                Icons.account_tree_outlined,
                () => setState(() {
                  if (files.currentContext != null &&
                      !mobileTree &&
                      (context.size?.width ?? 1000) < 760) {
                    showFiles = true;
                    mobileTree = true;
                  } else {
                    showFiles = !showFiles;
                    mobileTree = showFiles;
                  }
                }),
                active: showFiles,
              ),
              const Spacer(),
              tool('模型配置', Icons.tune, busy ? null : () => run(settings)),
            ],
          ),
        ),
        const Divider(height: 1, color: Color(0xffe6ebf5)),
        Expanded(
          child: turns.isEmpty && pendingQuestion == null && stream == null
              ? Center(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 52,
                          height: 52,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: const Color(0xffeef2ff),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: const Text(
                            '✦',
                            style: TextStyle(
                              color: Color(0xff4966d8),
                              fontSize: 25,
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        const _UiLabel(
                          '与 AI 对话',
                          style: TextStyle(
                            color: Color(0xff233451),
                            fontSize: 26,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const _UiLabel(
                          '想了解这台服务器的什么？',
                          style: TextStyle(color: muted),
                        ),
                        const SizedBox(height: 26),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final p in ['查看显卡信息', '列出已停止的容器', '查看主目录'])
                              OutlinedButton(
                                onPressed: () => prompt.text = p,
                                child: Text('$p  ›'),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    NotificationListener<ScrollMetricsNotification>(
                      onNotification: (n) {
                        if (n.depth == 0) syncScrollButton(n.metrics);
                        return false;
                      },
                      child: NotificationListener<ScrollUpdateNotification>(
                        onNotification: (n) {
                          if (n.depth == 0) {
                            follow = n.metrics.extentAfter <= 1;
                            syncScrollButton(n.metrics);
                          }
                          return false;
                        },
                        child: ListView(
                          controller: scroll,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 12,
                          ),
                          children: [
                            for (var i = 0; i < turns.length; i++)
                              turn(turns[i], i),
                            if (pendingQuestion != null)
                              Align(
                                alignment: Alignment.centerRight,
                                child: Text(pendingQuestion!),
                              ),
                            if (presentingProgress &&
                                (process.isNotEmpty || !answering))
                              PiProgress(
                                key: ObjectKey(stream),
                                entries: process,
                                active: !answering,
                              ),
                            if (draft.isNotEmpty) Text(draft),
                          ],
                        ),
                      ),
                    ),
                    if (awayFromBottom)
                      Positioned(
                        bottom: 6,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: Opacity(
                            opacity: .72,
                            child: IconButton.outlined(
                              tooltip: _ui(context,'跳到最新消息'),
                              style: IconButton.styleFrom(
                                backgroundColor: Colors.white,
                                minimumSize: const Size.square(34),
                                side: const BorderSide(
                                  color: Color(0xffcbd9f6),
                                ),
                              ),
                              icon: const Icon(Icons.arrow_downward, size: 18),
                              onPressed: () {
                                follow = true;
                                latest();
                              },
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
        if (status.isNotEmpty)
          Text(status, style: const TextStyle(color: muted, fontSize: 12)),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 920),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              border: Border.all(color: const Color(0xffcbd9f6)),
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: [
                Focus(
                  onKeyEvent: (node, event) {
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.keyV &&
                        (HardwareKeyboard.instance.isControlPressed ||
                            HardwareKeyboard.instance.isMetaPressed) &&
                        !busy) {
                      run(() => pasteImage(textFallback: true));
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: TextField(
                    controller: prompt,
                    focusNode: composerFocus,
                    minLines: 2,
                    maxLines: 4,
                    maxLength: 8000,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      counterText: '',
                      hintText: _ui(context,'询问服务器状态，或输入管理请求…'),
                    ),
                  ),
                ),
                Row(
                  children: [
                    IconButton(
                      tooltip: _ui(context,'清空当前对话'),
                      icon: const Icon(Icons.clear_all, size: 18),
                      onPressed: busy
                          ? null
                          : () => run(() async {
                              if (await confirm('清空当前对话？历史会话仍可打开。') &&
                                  mounted) {
                                setState(clear);
                              }
                            }),
                    ),
                    PopupMenuButton<String>(
                      tooltip: _ui(context,'添加附件'),
                      enabled: !busy,
                      icon: const Icon(Icons.attach_file),
                      onSelected: (v) => run(() async {
                        if (v == 'paste') {
                          await pasteImage();
                        } else {
                          final picked = await FilePicker.pickFiles();
                          if (mounted && picked.isNotEmpty) {
                            await attach(
                              picked.map((f) => f.path).whereType<String>(),
                            );
                          }
                        }
                      }),
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'file', child: _UiLabel('上传附件')),
                        PopupMenuItem(value: 'paste', child: _UiLabel('粘贴剪贴板图片')),
                      ],
                    ),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: models.isEmpty
                            ? const SizedBox.shrink()
                            : Tooltip(
                                message: model,
                                child: PopupMenuButton<String>(
                                  tooltip: '',
                                  enabled: !busy,
                                  initialValue: model,
                                  position: PopupMenuPosition.over,
                                  onSelected: (value) =>
                                      setState(() => model = value),
                                  itemBuilder: (_) => [
                                    for (final name in models)
                                      CheckedPopupMenuItem(
                                        value: name,
                                        checked: name == model,
                                        child: Text(name),
                                      ),
                                  ],
                                  child: Container(
                                    constraints: const BoxConstraints(
                                      maxWidth: 420,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 7,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xfff5f7fa),
                                      borderRadius: BorderRadius.circular(18),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Flexible(
                                          child: Text(
                                            model,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 13,
                                              color: ink,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        const Icon(
                                          Icons.expand_more,
                                          size: 16,
                                          color: muted,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (stream != null)
                      TextButton(
                        onPressed: () => stream?.close(),
                        child: const _UiLabel('停止生成'),
                      )
                    else
                      IconButton.filled(
                        tooltip: _ui(context,'发送'),
                        style: IconButton.styleFrom(
                          backgroundColor: const Color(0xff175960),
                        ),
                        icon: const Icon(Icons.arrow_upward),
                        onPressed: busy ? null : () => run(generate),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 5),
          child: _UiLabel(
            'Enter 发送 · Shift + Enter 换行',
            style: TextStyle(fontSize: 11, color: muted),
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, c) {
        final tree = _FilesPanel(
          key: files,
          api: widget.api,
          notify: widget.notify,
          insertPath: insertPath,
        );
        final wide = c.maxWidth >= 760;
        final historyPane = Material(
          color: const Color(0xfff9fafc),
          child: Column(
            children: [
              ListTile(
                title: const _UiLabel('历史会话'),
                trailing: IconButton(
                  tooltip: _ui(context,'收起历史会话'),
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() => showHistory = false),
                ),
              ),
              Expanded(
                child: sessions.isEmpty
                    ? const Center(child: _UiLabel('暂无会话'))
                    : ListView(
                        children: [
                          for (final row in sessions)
                            ListTile(
                              dense: true,
                              selected: id == row['id'],
                              title: Text(
                                row['title'],
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                DateTime.fromMillisecondsSinceEpoch(
                                  row['updated'] * 1000,
                                ).toLocal().toString().split('.').first,
                              ),
                              onTap: busy
                                  ? null
                                  : () => run(() => openHistory(row['id'])),
                              trailing: IconButton(
                                tooltip: _ui(context,'删除会话'),
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 16,
                                ),
                                onPressed: busy
                                    ? null
                                    : () => run(() async {
                                        if (await confirm(
                                          '删除「${row['title']}」？',
                                        )) {
                                          await call('delete_session', {
                                            'id': row['id'],
                                          });
                                          if (mounted) {
                                            setState(() {
                                              if (id == row['id']) clear();
                                              sessions.remove(row);
                                            });
                                          }
                                        }
                                      }),
                              ),
                            ),
                        ],
                      ),
              ),
            ],
          ),
        );
        final treePane = Material(
          color: const Color(0xfffafbfd),
          child: Column(
            children: [
              ListTile(
                dense: true,
                title: const _UiLabel('服务器目录'),
                trailing: IconButton(
                  tooltip: _ui(context,'收起目录'),
                  icon: const Icon(Icons.close, size: 16),
                  onPressed: () => setState(() => showFiles = false),
                ),
              ),
              Expanded(child: tree),
              const Padding(
                padding: EdgeInsets.all(6),
                child: _UiLabel(
                  '拖动文件路径到输入框；拖动文件到目录以上传',
                  style: TextStyle(color: muted, fontSize: 11),
                ),
              ),
            ],
          ),
        );
        final treeVisible =
            showFiles &&
            (wide || mobileTree) &&
            (!showHistory || c.maxWidth >= 1050);
        return Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: const Color(0xffdbe3ef)),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              Offstage(
                offstage: !treeVisible,
                child: SizedBox(
                  width: min(treeWidth, c.maxWidth * .8),
                  child: treePane,
                ),
              ),
              if (treeVisible && wide)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (d) => setState(
                    () => treeWidth = (treeWidth + d.delta.dx).clamp(
                      180.0,
                      min(520.0, c.maxWidth - (showHistory ? 570 : 360)),
                    ),
                  ),
                  child: const MouseRegion(
                    cursor: SystemMouseCursors.resizeColumn,
                    child: SizedBox(
                      width: 6,
                      height: double.infinity,
                      child: VerticalDivider(width: 1),
                    ),
                  ),
                ),
              if (showHistory)
                SizedBox(width: min(230, c.maxWidth * .8), child: historyPane),
              if (wide || (!treeVisible && !showHistory))
                Expanded(
                  child: DropTarget(
                    enable: !busy,
                    onDragDone: (e) {
                      final hit = HitTestResult();
                      WidgetsBinding.instance.hitTestInView(
                        hit,
                        e.globalPosition,
                        View.of(context).viewId,
                      );
                      if (hit.path.any(
                        (entry) =>
                            entry.target is RenderMetaData &&
                            identical(
                              (entry.target as RenderMetaData).metaData,
                              this,
                            ),
                      )) {
                        run(() => _withDroppedFiles(e, attach));
                      }
                    },
                    child: MetaData(
                      metaData: this,
                      behavior: HitTestBehavior.opaque,
                      child: DragTarget<String>(
                        onAcceptWithDetails: (d) => insertPath(d.data),
                        builder: (_, _, _) => chat,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _ModelSettings extends StatefulWidget {
  const _ModelSettings({required this.config, required this.api});
  final _Json config;
  final ServerApi api;
  @override
  State<_ModelSettings> createState() => _ModelSettingsState();
}

class _ModelSettingsState extends State<_ModelSettings> {
  late final endpoint = TextEditingController(
    text: widget.config['endpoint'] ?? '',
  );
  final secret = TextEditingController(), custom = TextEditingController();
  late final selected = <String>{
    ...(widget.config['models'] as List? ?? []).cast<String>(),
  };
  final catalog = <String>{};
  String hint = '';
  bool saving = false, fetching = false;
  int revision = 0;
  @override
  void initState() {
    super.initState();
    if (endpoint.text.isNotEmpty) fetch();
  }

  @override
  void dispose() {
    endpoint.dispose();
    secret.dispose();
    custom.dispose();
    super.dispose();
  }

  _Json get fields => {
    'endpoint': endpoint.text.trim(),
    if (secret.text.trim().isNotEmpty) 'key': secret.text.trim(),
  };
  Future<void> fetch() async {
    final ticket = ++revision;
    setState(() {
      fetching = true;
      hint = '正在获取模型列表…';
    });
    try {
      final data = await widget.api.call({
        'op': 'playground_models',
        ...fields,
      });
      if (!mounted || ticket != revision) return;
      setState(() {
        catalog
          ..clear()
          ..addAll((data['models'] as List).cast<String>());
        hint = '已获取 ${catalog.length} 个模型';
      });
    } catch (e) {
      if (mounted && ticket == revision) setState(() => hint = '$e，可手动添加模型 ID');
    } finally {
      if (mounted && ticket == revision) setState(() => fetching = false);
    }
  }

  Future<void> save() async {
    if (selected.isEmpty) {
      setState(() => hint = '请至少加入一个模型');
      return;
    }
    setState(() => saving = true);
    try {
      await widget.api.call({
        'op': 'playground_save_config',
        ...fields,
        'model': selected.contains(widget.config['model'])
            ? widget.config['model']
            : selected.first,
        'models': selected.toList(),
      });
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          saving = false;
          hint = '$e';
        });
      }
    }
  }

  void invalidate(bool reset) {
    setState(() {
      revision++;
      fetching = false;
      catalog.clear();
      if (reset) selected.clear();
      hint = '';
    });
  }

  @override
  Widget build(BuildContext context) => MacDialog(
    title: const _UiLabel('模型配置'),
    content: SizedBox(
      width: 450,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: endpoint,
              enabled: !saving,
              onChanged: (_) => invalidate(true),
              decoration: InputDecoration(
                labelText: _ui(context,'OpenAI 兼容 API 基础地址'),
              ),
            ),
            TextField(
              controller: secret,
              enabled: !saving,
              onChanged: (_) => invalidate(false),
              obscureText: true,
              decoration: InputDecoration(
                labelText: 'API Key',
                hintText: widget.config['hasKey'] == true
                    ? '同地址留空保留已保存的密钥'
                    : '本地免密模型可留空',
              ),
            ),
            TextButton.icon(
              onPressed: saving || fetching ? null : fetch,
              icon: const Icon(Icons.refresh),
              label: const _UiLabel('刷新模型列表'),
            ),
            for (final m in {...catalog, ...selected})
              CheckboxListTile(
                title: Text(m),
                value: selected.contains(m),
                onChanged: saving
                    ? null
                    : (v) => setState(() {
                        catalog.add(m);
                        if (v == true) {
                          selected.add(m);
                        } else {
                          selected.remove(m);
                        }
                      }),
              ),
            TextField(
              controller: custom,
              maxLength: 200,
              decoration: InputDecoration(
                labelText: _ui(context,'手动添加模型 ID'),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.add),
                  onPressed: saving
                      ? null
                      : () {
                          final m = custom.text.trim();
                          if (m.isNotEmpty) {
                            setState(() {
                              selected.add(m);
                              custom.clear();
                            });
                          }
                        },
                ),
              ),
            ),
            if (hint.isNotEmpty) Text(hint),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: saving ? null : () => Navigator.pop(context),
        child: const _UiLabel('取消'),
      ),
      FilledButton(onPressed: saving ? null : save, child: const _UiLabel('保存配置')),
    ],
  );
}
