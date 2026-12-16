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
    final req = await api._http.postUrl(api._endpoint('/v1/playground'));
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

// Keep the desktop palette local to Playground, including its pop-up menus.
ThemeData _playgroundTheme(ThemeData theme) {
  final dark = theme.brightness == Brightness.dark;
  final colors = theme.colorScheme.copyWith(
    primary: dark ? const Color(0xff409cff) : const Color(0xff007aff),
    onPrimary: Colors.white,
    surface: dark ? const Color(0xff242427) : Colors.white,
    onSurface: dark ? const Color(0xfff5f5f7) : const Color(0xff1d1d1f),
    onSurfaceVariant: dark ? const Color(0xffb1b1b8) : const Color(0xff696970),
    surfaceContainerLow: dark
        ? const Color(0xff303034)
        : const Color(0xfff6f6f8),
    surfaceContainer: dark ? const Color(0xff29292c) : const Color(0xffededf0),
    outlineVariant: dark ? Colors.white12 : const Color(0xffe5e5e8),
  );
  final text = theme.textTheme.apply(
    bodyColor: colors.onSurface,
    displayColor: colors.onSurface,
  );
  return theme.copyWith(
    colorScheme: colors,
    dividerColor: colors.outlineVariant,
    cardTheme: theme.cardTheme.copyWith(color: colors.surfaceContainerLow),
    popupMenuTheme: macPopupMenuTheme(theme),
    splashFactory: NoSplash.splashFactory,
    textTheme: text.copyWith(
      bodyMedium: text.bodyMedium?.copyWith(
        fontSize: 14,
        letterSpacing: 0,
        height: 1.5,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: colors.onSurfaceVariant,
        fixedSize: const Size.square(30),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
  );
}

// flutter_markdown_plus reads Flutter's own Material theme. Supply the
// desktop text colors explicitly because the app uses material_ui.
MarkdownStyleSheet _playgroundMarkdown(ThemeData theme) {
  final colors = theme.colorScheme;
  final body = theme.textTheme.bodyMedium!;
  TextStyle heading(double size) =>
      body.copyWith(fontSize: size, fontWeight: FontWeight.w600);
  return MarkdownStyleSheet(
    p: body,
    h1: heading(20),
    h2: heading(18),
    h3: heading(16),
    h4: heading(14),
    h5: heading(14),
    h6: heading(14),
    strong: body.copyWith(fontWeight: FontWeight.w600),
    em: body.copyWith(fontStyle: FontStyle.italic),
    del: body.copyWith(decoration: TextDecoration.lineThrough),
    listBullet: body,
    a: body.copyWith(color: colors.primary),
    code: body.copyWith(
      fontFamily: 'monospace',
      fontSize: 13,
      backgroundColor: colors.surfaceContainerLow,
    ),
    codeblockDecoration: const BoxDecoration(),
    codeblockPadding: EdgeInsets.zero,
    tableBody: body,
    tableHead: heading(14),
    tableBorder: TableBorder.all(color: colors.outlineVariant),
    tableCellsPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
    blockquote: body.copyWith(color: colors.onSurfaceVariant),
    blockquoteDecoration: BoxDecoration(
      color: colors.surfaceContainerLow,
      border: Border(left: BorderSide(color: colors.primary, width: 3)),
    ),
  );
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
    final language = child is md.Element
        ? child.attributes['class']?.replaceFirst('language-', '') ?? ''
        : '';
    return _PlaygroundCode(
      code: code,
      language: language,
      executable: const {'sh', 'bash', 'shell', 'zsh'}.contains(language),
      execute: execute,
    );
  }
}

class _PlaygroundCode extends StatelessWidget {
  const _PlaygroundCode({
    required this.code,
    required this.language,
    required this.executable,
    this.execute,
  });

  final String code, language;
  final bool executable;
  final ValueChanged<String>? execute;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
            child: Row(
              children: [
                Icon(
                  executable ? Icons.terminal_rounded : Icons.code_rounded,
                  size: 16,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    language,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                if (executable)
                  TextButton.icon(
                    onPressed: execute == null ? null : () => execute!(code),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      textStyle: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(fontSize: 12, fontWeight: FontWeight.w500),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                    ),
                    icon: const Icon(Icons.play_arrow_rounded, size: 16),
                    label: const _UiLabel('执行命令'),
                  ),
                IconButton(
                  tooltip: _ui(context, '复制代码'),
                  icon: const Icon(Icons.copy_rounded, size: 15),
                  onPressed: () => Clipboard.setData(ClipboardData(text: code)),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: colors.outlineVariant),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Text(
              code,
              style: TextStyle(
                color: colors.onSurface,
                fontFamily: 'monospace',
                fontSize: 13,
                height: 1.5,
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
    final colors = Theme.of(context).colorScheme;
    final accent = thinking
        ? colors.onSurfaceVariant
        : failed
        ? colors.error
        : complete
        ? colors.brightness == Brightness.dark
              ? const Color(0xff54d58a)
              : const Color(0xff218854)
        : colors.primary;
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
                    color: accent,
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
                      color: colors.surface,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: colors.outlineVariant),
                    ),
                    constraints: const BoxConstraints(maxHeight: 210),
                    child: SingleChildScrollView(
                      primary: false,
                      child: Text(
                        detail,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.5,
                          color: colors.onSurface,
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
    final colors = Theme.of(context).colorScheme;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: colors.outlineVariant),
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
            color: colors.surfaceContainerLow,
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
                            color: widget.active
                                ? colors.primary
                                : colors.onSurfaceVariant,
                          ),
                          const SizedBox(width: 7),
                          Flexible(
                            child: _UiLabel(
                              widget.active ? 'Pi 正在思考与执行…' : '思考与执行过程',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Icon(
                            expanded ? Icons.expand_more : Icons.chevron_right,
                            size: 16,
                            color: colors.onSurfaceVariant,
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
  double treeWidth = 238;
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
      builder: (ctx) => Theme(
        data: _playgroundTheme(Theme.of(ctx)),
        child: _ModelSettings(config: config, api: widget.api),
      ),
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

  Widget commandEntry(BuildContext context, _Json message, dynamic entry) {
    final command = entry['kind'] == 'command';
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: SelectionArea(
        child: _PlaygroundCode(
          code: entry['text'],
          language: command ? 'Shell' : _ui(context, '命令输出'),
          executable: command,
          execute: busy
              ? null
              : (code) => run(() => executeCommand(message, code)),
        ),
      ),
    );
  }

  Widget userBubble(String text) => Container(
    padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 14),
    decoration: const BoxDecoration(
      color: Color(0xff0071e3),
      borderRadius: BorderRadius.only(
        topLeft: Radius.circular(17),
        topRight: Radius.circular(17),
        bottomLeft: Radius.circular(17),
        bottomRight: Radius.circular(5),
      ),
    ),
    child: Text(
      text,
      style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.45),
    ),
  );

  Widget turn(BuildContext context, _Json message, int index) {
    final colors = Theme.of(context).colorScheme;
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
          tooltip: _ui(context, '复制'),
          icon: const Icon(Icons.copy, size: 16),
          onPressed: () =>
              Clipboard.setData(ClipboardData(text: message['text'])),
        ),
        if (assistant)
          PopupMenuButton<String>(
            tooltip: _ui(context, '回复选项'),
            icon: const Icon(Icons.more_horiz_rounded, size: 18),
            padding: EdgeInsets.zero,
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
            tooltip: _ui(context, '重新生成'),
            icon: const Icon(Icons.refresh, size: 18),
            onPressed: busy ? null : () => run(() => generate(index)),
          ),
        IconButton(
          tooltip: _ui(context, '删除消息'),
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
    final details = [
      if (meta['completed'] != null)
        DateTime.fromMillisecondsSinceEpoch(meta['completed'])
            .toLocal()
            .toString()
            .split('.')
            .first,
      if (assistant && meta['elapsed'] != null)
        '${(meta['elapsed'] / 1000).toStringAsFixed(1)} 秒',
      if (meta['input'] != null)
        '输入 ${meta['input']} · 输出 ${meta['output']} tokens',
    ].join(' · ');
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
            widthFactor: assistant ? 1 : .85,
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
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
                        styleSheet: _playgroundMarkdown(Theme.of(context)),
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
                    SelectionArea(
                      child: assistant
                          ? Text(
                              message['text'],
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 13,
                              ),
                            )
                          : userBubble(message['text']),
                    ),
                  for (final e in entries.where(
                    (e) => ['command', 'result'].contains(e['kind']),
                  ))
                    commandEntry(context, message, e),
                  IgnorePointer(
                    ignoring: !showTools,
                    child: Opacity(
                      opacity: showTools ? 1 : 0,
                      child: Row(
                        mainAxisAlignment: assistant
                            ? MainAxisAlignment.start
                            : MainAxisAlignment.end,
                        children: [
                          if (meta['completed'] != null)
                            Flexible(
                              child: Tooltip(
                                message: details,
                                child: Text(
                                  details,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          const SizedBox(width: 4),
                          actions,
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget toolbar(BuildContext context, bool treeVisible) {
    final colors = Theme.of(context).colorScheme;
    Widget toggle(
      String label,
      IconData icon,
      bool selected,
      VoidCallback? action,
    ) => IconButton(
      tooltip: _ui(context, label),
      isSelected: selected,
      onPressed: action,
      icon: Icon(icon, size: 18),
      style: IconButton.styleFrom(
        backgroundColor: selected
            ? colors.primary.withValues(alpha: .12)
            : null,
        foregroundColor: selected ? colors.primary : colors.onSurfaceVariant,
      ),
    );
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Row(
        children: [
          toggle(
            '服务器目录',
            Icons.folder_outlined,
            treeVisible,
            () => setState(() {
              if (!treeVisible) showHistory = false;
              showFiles = !treeVisible;
              mobileTree = showFiles;
            }),
          ),
          const SizedBox(width: 4),
          toggle(
            '历史会话',
            Icons.history_rounded,
            showHistory,
            busy ? null : () => run(history),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              title.isEmpty ? _ui(context, '新对话') : title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            tooltip: _ui(context, '新对话'),
            onPressed: busy
                ? null
                : () {
                    setState(clear);
                    composerFocus.requestFocus();
                  },
            icon: const Icon(Icons.edit_square, size: 17),
          ),
          const SizedBox(width: 4),
          IconButton(
            tooltip: _ui(context, '模型配置'),
            onPressed: busy ? null : () => run(settings),
            icon: const Icon(Icons.tune_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  Widget welcome(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const suggestions = [
      ('查看显卡信息', Icons.memory_rounded, Color(0xff8870df)),
      ('列出已停止的容器', Icons.view_in_ar_rounded, Color(0xff1382ee)),
      ('查看主目录', Icons.folder_rounded, Color(0xff279cda)),
    ];
    return LayoutBuilder(
      builder: (_, bounds) {
        final compact = bounds.maxHeight < 285;
        final short = bounds.maxHeight < 190;
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!short) ...[
                  Image.asset(
                    'assets/macos-icons/playground.png',
                    width: compact ? 48 : 80,
                    excludeFromSemantics: true,
                  ),
                  const SizedBox(height: 4),
                  _UiLabel(
                    '与 AI 对话',
                    style: TextStyle(
                      fontSize: compact ? 17 : 22,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (!compact) ...[
                    const SizedBox(height: 4),
                    _UiLabel(
                      '想了解这台服务器的什么？',
                      style: TextStyle(
                        fontSize: 13,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                  SizedBox(height: compact ? 10 : 22),
                ],
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 320),
                  child: Material(
                    color: colors.surfaceContainerLow,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                      side: BorderSide(color: colors.outlineVariant),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final (text, icon, color) in suggestions) ...[
                          if (text != suggestions.first.$1)
                            Divider(
                              height: 1,
                              indent: 44,
                              color: colors.outlineVariant,
                            ),
                          InkWell(
                            onTap: () {
                              prompt.text = _ui(context, text);
                              composerFocus.requestFocus();
                            },
                            child: Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: compact ? 6 : 10,
                              ),
                              child: Row(
                                children: [
                                  Icon(icon, color: color, size: 19),
                                  const SizedBox(width: 11),
                                  Expanded(
                                    child: _UiLabel(
                                      text,
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ),
                                  Icon(
                                    Icons.north_west_rounded,
                                    size: 15,
                                    color: colors.onSurfaceVariant,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget transcript(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (turns.isEmpty && pendingQuestion == null && stream == null) {
      return welcome(context);
    }
    return Stack(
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
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 6),
              children: [
                for (var i = 0; i < turns.length; i++)
                  turn(context, turns[i], i),
                if (pendingQuestion != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: userBubble(pendingQuestion!),
                    ),
                  ),
                if (presentingProgress && (process.isNotEmpty || !answering))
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
            bottom: 8,
            left: 0,
            right: 0,
            child: Center(
              child: Material(
                color: colors.surface,
                elevation: 3,
                shadowColor: Colors.black26,
                shape: CircleBorder(
                  side: BorderSide(color: colors.outlineVariant),
                ),
                child: IconButton(
                  tooltip: _ui(context, '跳到最新消息'),
                  icon: const Icon(Icons.arrow_downward_rounded, size: 17),
                  onPressed: () {
                    follow = true;
                    latest();
                  },
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget modelPicker(BuildContext context) {
    final models = (config['models'] as List? ?? []).cast<String>();
    final colors = Theme.of(context).colorScheme;
    if (models.isEmpty) return const SizedBox.shrink();
    return Tooltip(
      message: model,
      child: PopupMenuButton<String>(
        tooltip: '',
        enabled: !busy,
        initialValue: model,
        onSelected: (value) => setState(() => model = value),
        itemBuilder: (_) => [
          for (final name in models)
            CheckedPopupMenuItem(
              value: name,
              height: 32,
              checked: name == model,
              child: Text(name, style: const TextStyle(fontSize: 13)),
            ),
        ],
        child: Container(
          constraints: const BoxConstraints(maxWidth: 380),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: colors.onSurface.withValues(alpha: .06),
            borderRadius: BorderRadius.circular(7),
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
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.unfold_more_rounded,
                size: 15,
                color: colors.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget composer(BuildContext context, bool compact) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        compact ? 12 : 20,
        4,
        compact ? 12 : 20,
        compact ? 10 : 0,
      ),
      child: ListenableBuilder(
        listenable: composerFocus,
        builder: (_, child) => DecoratedBox(
          decoration: BoxDecoration(
            color: colors.brightness == Brightness.dark
                ? colors.surfaceContainerLow
                : colors.surface,
            border: Border.all(
              color: composerFocus.hasFocus
                  ? colors.primary.withValues(alpha: .8)
                  : colors.onSurface.withValues(alpha: .18),
            ),
            borderRadius: BorderRadius.circular(15),
            boxShadow: [
              if (composerFocus.hasFocus)
                BoxShadow(
                  color: colors.primary.withValues(alpha: .18),
                  spreadRadius: 2,
                )
              else
                const BoxShadow(
                  color: Color(0x0c000000),
                  blurRadius: 8,
                  offset: Offset(0, 2),
                ),
            ],
          ),
          child: child,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 9, 10, 8),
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
                  minLines: compact ? 1 : 2,
                  maxLines: compact ? 2 : 4,
                  maxLength: 8000,
                  style: const TextStyle(
                    fontSize: 14,
                    height: 1.4,
                    letterSpacing: 0,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    contentPadding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
                    border: InputBorder.none,
                    counterText: '',
                    hintText: _ui(context, '询问服务器状态，或输入管理请求…'),
                    hintStyle: TextStyle(
                      fontSize: 14,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              Row(
                children: [
                  PopupMenuButton<String>(
                    tooltip: _ui(context, '添加附件'),
                    enabled: !busy,
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.attach_file_rounded, size: 18),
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
                      PopupMenuItem(
                        value: 'file',
                        height: 32,
                        child: _UiLabel('上传附件'),
                      ),
                      PopupMenuItem(
                        value: 'paste',
                        height: 32,
                        child: _UiLabel('粘贴剪贴板图片'),
                      ),
                    ],
                  ),
                  IconButton(
                    tooltip: _ui(context, '清空当前对话'),
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    onPressed: busy
                        ? null
                        : () => run(() async {
                            if (await confirm('清空当前对话？历史会话仍可打开。') && mounted) {
                              setState(clear);
                            }
                          }),
                  ),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: modelPicker(context),
                    ),
                  ),
                  const SizedBox(width: 10),
                  IconButton(
                    tooltip: _ui(context, stream != null ? '停止生成' : '发送'),
                    style: IconButton.styleFrom(
                      backgroundColor: stream != null
                          ? colors.onSurface
                          : const Color(0xff007aff),
                      foregroundColor: stream != null
                          ? colors.surface
                          : Colors.white,
                      disabledBackgroundColor: colors.onSurface.withValues(
                        alpha: .10,
                      ),
                      shape: const CircleBorder(),
                    ),
                    icon: Icon(
                      stream != null
                          ? Icons.stop_rounded
                          : Icons.arrow_upward_rounded,
                      size: 20,
                    ),
                    onPressed: stream != null
                        ? () => stream?.close()
                        : busy
                        ? null
                        : () => run(generate),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget chat(BuildContext context, bool treeVisible, bool compact) {
    final colors = Theme.of(context).colorScheme;
    return DropTarget(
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
              identical((entry.target as RenderMetaData).metaData, this),
        )) {
          run(() => _withDroppedFiles(e, attach));
        }
      },
      child: MetaData(
        metaData: this,
        behavior: HitTestBehavior.opaque,
        child: DragTarget<String>(
          onAcceptWithDetails: (d) => insertPath(d.data),
          builder: (_, _, _) => Column(
            children: [
              toolbar(context, treeVisible),
              Expanded(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 860),
                  child: Column(
                    children: [
                      Expanded(child: transcript(context)),
                      if (status.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 2,
                          ),
                          child: Tooltip(
                            message: status,
                            child: Text(
                              status,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: busy
                                    ? colors.onSurfaceVariant
                                    : colors.error,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ),
                      composer(context, compact),
                      if (!compact)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          child: _UiLabel(
                            'Enter 发送 · Shift + Enter 换行',
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget sidebar(
    BuildContext context, {
    required bool history,
    required Widget child,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainer,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 15, right: 7),
            child: SizedBox(
              height: 44,
              child: Row(
                children: [
                  Expanded(
                    child: _UiLabel(
                      history ? '历史会话' : '服务器目录',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: _ui(context, history ? '收起历史会话' : '收起目录'),
                    icon: const Icon(Icons.chevron_left_rounded, size: 18),
                    onPressed: () => setState(() {
                      if (history) {
                        showHistory = false;
                      } else {
                        showFiles = mobileTree = false;
                      }
                    }),
                  ),
                ],
              ),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }

  Widget historyList(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (sessions.isEmpty) {
      return Center(
        child: _UiLabel(
          '暂无会话',
          style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      itemCount: sessions.length,
      itemBuilder: (_, i) {
        final row = sessions[i];
        final selected = row['id'] == id;
        final date = DateTime.fromMillisecondsSinceEpoch(row['updated'] * 1000);
        return Material(
          color: selected ? colors.primary : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: busy ? null : () => run(() => openHistory(row['id'])),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 3, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          row['title'],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: selected ? Colors.white : colors.onSurface,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          date.toLocal().toString().substring(0, 16),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: selected
                                ? Colors.white
                                : colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: _ui(context, '删除会话'),
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 16,
                      color: selected ? Colors.white : colors.onSurfaceVariant,
                    ),
                    onPressed: busy
                        ? null
                        : () => run(() async {
                            if (await confirm('删除「${row['title']}」？')) {
                              await call('delete_session', {'id': row['id']});
                              if (mounted) {
                                setState(() {
                                  if (id == row['id']) clear();
                                  sessions.remove(row);
                                });
                              }
                            }
                          }),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget layout(BuildContext context, BoxConstraints bounds) {
    final colors = Theme.of(context).colorScheme;
    final wide = bounds.maxWidth >= 640;
    final treeVisible =
        showFiles &&
        (wide || mobileTree) &&
        (!showHistory || bounds.maxWidth >= 1050);
    final overlay = !wide && (treeVisible || showHistory);
    final historyWidth = showHistory ? min(230.0, bounds.maxWidth * .82) : 0.0;
    final maxTreeWidth = wide
        ? min(480.0, bounds.maxWidth - (treeVisible ? historyWidth : 0) - 380)
        : bounds.maxWidth * .82;
    final width = min(treeWidth, maxTreeWidth);
    final treeEnd = treeVisible ? width : 0.0;
    final compact = bounds.maxHeight < 360;

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          left: wide ? treeEnd + historyWidth : 0,
          child: ExcludeFocus(
            excluding: overlay,
            child: chat(context, treeVisible, compact),
          ),
        ),
        if (overlay)
          ModalBarrier(
            color: Colors.black.withValues(alpha: .14),
            onDismiss: () => setState(() {
              mobileTree = false;
              showHistory = false;
            }),
          ),
        // Keep the current directory alive for cd, uploads and pasted images.
        Positioned(
          top: 0,
          bottom: 0,
          left: 0,
          width: width,
          child: Offstage(
            offstage: !treeVisible,
            child: sidebar(
              context,
              history: false,
              child: Column(
                children: [
                  Expanded(
                    child: _FilesPanel(
                      key: files,
                      api: widget.api,
                      notify: widget.notify,
                      insertPath: (path) {
                        insertPath(path);
                        if (overlay) setState(() => mobileTree = false);
                      },
                    ),
                  ),
                  if (!compact)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      child: _UiLabel(
                        '拖到输入框可插入路径\n拖到目录可上传文件',
                        style: TextStyle(
                          color: colors.onSurfaceVariant,
                          fontSize: 11,
                          height: 1.4,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (showHistory)
          Positioned(
            top: 0,
            bottom: 0,
            left: treeEnd,
            width: historyWidth,
            child: sidebar(context, history: true, child: historyList(context)),
          ),
        if (treeVisible && wide)
          Positioned(
            top: 0,
            bottom: 0,
            left: width - 3,
            width: 6,
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragUpdate: (d) => setState(() {
                  treeWidth = (width + d.delta.dx).clamp(188.0, maxTreeWidth);
                }),
                child: VerticalDivider(width: 1, color: colors.outlineVariant),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final framed =
        context.getInheritedWidgetOfExactType<_DesktopWindowTitleScope>() !=
        null;
    final theme = _playgroundTheme(Theme.of(context));
    return Theme(
      data: theme,
      child: Material(
        color: theme.colorScheme.surface,
        borderRadius: framed ? BorderRadius.zero : BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(builder: layout),
      ),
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
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(7),
      borderSide: BorderSide(color: colors.onSurface.withValues(alpha: .16)),
    );
    return MacDialog(
      title: const _UiLabel('模型配置'),
      content: InputDecorationTheme(
        data: InputDecorationThemeData(
          isDense: true,
          filled: true,
          fillColor: colors.surfaceContainerLow,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 11,
          ),
          enabledBorder: border,
          focusedBorder: border.copyWith(
            borderSide: BorderSide(color: colors.primary, width: 1.5),
          ),
          labelStyle: theme.textTheme.bodySmall,
          hintStyle: theme.textTheme.bodySmall?.copyWith(
            color: colors.onSurfaceVariant,
          ),
          suffixIconConstraints: const BoxConstraints.tightFor(
            width: 34,
            height: 30,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: endpoint,
              style: theme.textTheme.bodyMedium,
              enabled: !saving,
              onChanged: (_) => invalidate(true),
              decoration: InputDecoration(
                labelText: _ui(context, 'OpenAI 兼容 API 基础地址'),
              ),
            ),
            const SizedBox(height: 15),
            TextField(
              controller: secret,
              style: theme.textTheme.bodyMedium,
              enabled: !saving,
              onChanged: (_) => invalidate(false),
              obscureText: true,
              decoration: InputDecoration(
                labelText: 'API Key',
                hintText: _ui(
                  context,
                  widget.config['hasKey'] == true
                      ? '同地址留空保留已保存的密钥'
                      : '本地免密模型可留空',
                ),
              ),
            ),
            TextButton.icon(
              onPressed: saving || fetching ? null : fetch,
              style: TextButton.styleFrom(
                textStyle: theme.textTheme.labelMedium,
                alignment: Alignment.centerLeft,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const _UiLabel('刷新模型列表'),
            ),
            for (final m in {...catalog, ...selected})
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                visualDensity: VisualDensity.compact,
                title: Text(m, style: theme.textTheme.bodySmall),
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
            const SizedBox(height: 10),
            TextField(
              controller: custom,
              style: theme.textTheme.bodyMedium,
              enabled: !saving,
              maxLength: 200,
              decoration: InputDecoration(
                counterText: '',
                labelText: _ui(context, '手动添加模型 ID'),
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
            if (hint.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  hint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: saving ? null : () => Navigator.pop(context),
          child: const _UiLabel('取消'),
        ),
        FilledButton(
          onPressed: saving ? null : save,
          child: const _UiLabel('保存配置'),
        ),
      ],
    );
  }
}
