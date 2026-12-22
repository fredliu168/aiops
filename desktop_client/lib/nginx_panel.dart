part of 'main.dart';

Future<bool> _confirmNginx(
  BuildContext context,
  String title,
  String message,
  String action,
) async =>
    await showMacDialog<bool>(
      context: context,
      builder: (ctx) => MacDialog(
        title: _UiLabel(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: _UiLabel(action),
          ),
        ],
      ),
    ) ??
    false;

typedef _NginxFile = ({String name, num? bytes, int? modified});

class _NginxPanel extends StatefulWidget {
  const _NginxPanel({super.key, required this.api});
  final ServerApi api;
  @override
  State<_NginxPanel> createState() => _NginxPanelState();
}

class _NginxPanelState extends State<_NginxPanel> {
  _ServiceProblem? problem;
  bool canValidate = true;
  String get root => dirs.first;
  String get confDir => '$root/conf.d';
  List<String> dirs = const [
    'etc/nginx',
    'etc/nginx/conf.d',
    'etc/nginx/sites-available',
  ];
  Map<String, List<_NginxFile>> groups = {};
  final search = TextEditingController();
  final scroll = ScrollController();
  String selected = '';
  ({String title, String detail, bool failed})? note;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    run(load);
  }

  @override
  void dispose() {
    search.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() task) async {
    if (busy) return;
    setState(() {
      busy = true;
      note = null;
    });
    try {
      await task();
    } catch (e) {
      if (mounted) {
        setState(
          () => note = (title: '操作失败', detail: e.toString(), failed: true),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> load() async {
    final found = <String, List<_NginxFile>>{}, errors = <String>[];
    String? warning;
    if (widget.api is _SshWorkspace) {
      try {
        final info = await widget.api.call({'op': 'nginxinfo'});
        if (!mounted) return;
        if (info case {'issue': String code}) {
          setState(
            () => problem = _ServiceProblem(code, info['detail'] as String?),
          );
          return;
        }
        dirs = (info['dirs'] as List).cast<String>();
        if (!dirs.contains(selected)) selected = '';
        canValidate = info['executable'] != null && info['main'] == true;
        if (!canValidate) {
          warning = info['main'] == true
              ? (_english(context)
                    ? 'Nginx executable not found'
                    : '未找到 Nginx 可执行文件')
              : (_english(context)
                    ? 'nginx.conf not found'
                    : '未找到主配置 nginx.conf');
        }
      } catch (e) {
        if (mounted) {
          setState(() => problem = _ServiceProblem.failed(e));
        }
        return;
      }
    }
    for (final dir in dirs) {
      final files = found[dir] = [];
      try {
        String? after;
        do {
          if (!mounted) return;
          final page = await widget.api.call({
            'op': 'page',
            'path': dir,
            'after': after,
            'hide_hidden': true,
          });
          for (final item in page['entries']) {
            final name = item['name'] as String;
            if (item['kind'] == 'file' &&
                !name.contains('/') &&
                (dir == root
                    ? name == 'nginx.conf'
                    : dir != confDir || name.endsWith('.conf'))) {
              files.add((
                name: name,
                bytes: item['bytes'] as num?,
                modified: (item['modified'] as num?)?.toInt(),
              ));
            }
          }
          after = page['next'];
        } while (after != null);
      } catch (e) {
        errors.add('/$dir：${e.toString().replaceFirst('Bad state: ', '')}');
      }
    }
    if (mounted) {
      setState(() {
        groups = found;
        problem =
            errors.length == dirs.length &&
                found.values.every((files) => files.isEmpty)
            ? _ServiceProblem('load', errors.join('\n'))
            : null;
        if (errors.isNotEmpty) {
          note = (title: '无法读取部分目录', detail: errors.join('\n'), failed: true);
        } else if (warning != null) {
          note = (title: warning, detail: '/$root', failed: true);
        }
      });
    }
  }

  Future<void> edit([String? path]) async {
    final api = widget.api;
    Uint8List? bytes;
    if (path != null) {
      bytes = base64Decode(
        (await api.call({'op': 'read', 'path': path}))['data'],
      );
    }
    if (!mounted) return;
    final text = bytes == null ? '' : utf8.decode(bytes);
    _openFloatingEditor(
      context,
      (_, _) => FilledButtonTheme(
        data: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: _settingsBlue,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(7),
            ),
          ),
        ),
        child: _NginxEditor(
          api: api,
          confDir: confDir,
          path: path,
          bytes: bytes,
          text: text,
        ),
      ),
      title: path?.split('/').last ?? _ui(context, '新建 Nginx 配置'),
      iconAsset: 'assets/macos-icons/nginx.png',
      onClosed: (saved) {
        if (!saved || !mounted) return;
        if (path == null) {
          // New files always go into conf.d, even from a filtered view.
          search.clear();
          updateFilter(selected.isEmpty ? '' : confDir);
        }
        run(load);
      },
    );
  }

  Future<void> remove(String path) async {
    if (!await _confirmNginx(
          context,
          '删除配置文件？',
          '/$path\n${_ui(context, '删除后无法撤销。')}',
          '删除',
        ) ||
        !mounted) {
      return;
    }
    await widget.api.call({'op': 'delete', 'path': path, 'recursive': false});
    await load();
  }

  Future<void> validate(bool reload) async {
    if (reload &&
        !await _confirmNginx(
          context,
          '检查并重载 Nginx？',
          _ui(context, '配置检查通过后，将应用到当前服务器上运行的 Nginx。'),
          '检查并重载',
        )) {
      return;
    }
    if (!mounted) return;
    final r = await widget.api.call({
      'op': 'nginxcheck',
      'reload': reload,
      if (widget.api is _SshWorkspace) 'root': root,
    });
    if (mounted) {
      setState(
        () => note = (
          title: reload ? '已重载 Nginx' : '配置检查通过',
          detail: r['message']?.toString() ?? '',
          failed: false,
        ),
      );
    }
  }

  void updateFilter([String? folder]) {
    setState(() {
      if (folder != null) selected = folder;
    });
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  String folderLabel(String dir) => switch (dir) {
    '' => _ui(context, '全部配置'),
    _ when dir == root => _ui(context, '主配置'),
    _ => dir.split('/').last,
  };

  Widget sidebar(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget item(String dir) {
      final active = selected == dir;
      final count = dir.isEmpty
          ? groups.values.fold<int>(0, (n, files) => n + files.length)
          : groups[dir]?.length ?? 0;
      final label = folderLabel(dir);
      return Semantics(
        selected: active,
        child: Material(
          color: active ? _settingsBlue : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => updateFilter(dir),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
              child: Row(
                children: [
                  if (dir.isEmpty)
                    Icon(
                      Icons.layers_outlined,
                      size: 19,
                      color: active ? Colors.white : colors.primary,
                    )
                  else
                    Image.asset(
                      'assets/macos-icons/folder.png',
                      width: 19,
                      height: 19,
                    ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                        color: active ? Colors.white : colors.onSurface,
                      ),
                    ),
                  ),
                  if (groups.containsKey(dir) ||
                      dir.isEmpty && groups.isNotEmpty)
                    Text(
                      '$count',
                      style: TextStyle(
                        fontSize: 11,
                        color: active ? Colors.white : colors.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Material(
      color: colors.surfaceContainer,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(10, 15, 10, 10),
        children: [
          Row(
            children: [
              Image.asset(
                'assets/macos-icons/nginx.png',
                width: 45,
                height: 45,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Nginx',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '/$root',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          item(''),
          Padding(
            padding: const EdgeInsets.fromLTRB(9, 18, 0, 5),
            child: _UiLabel(
              '配置目录',
              style: TextStyle(
                fontSize: 11,
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          for (final dir in dirs) item(dir),
        ],
      ),
    );
  }

  Widget toolbar(BuildContext context, double width, bool hasSidebar) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final english = _english(context);
    Widget action(
      String label,
      IconData icon,
      Future<void> Function() task, {
      bool iconOnly = false,
      bool primary = false,
      bool enabled = true,
    }) => _MacPanelAction(
      label,
      icon,
      iconOnly: iconOnly,
      primary: primary,
      onPressed: busy || !enabled ? null : () => run(task),
    );

    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Row(
        children: [
          if (!hasSidebar) ...[
            PopupMenuButton<String>(
              tooltip: _ui(context, '配置目录'),
              initialValue: selected,
              padding: EdgeInsets.zero,
              icon: Icon(
                Icons.folder_outlined,
                size: 18,
                color: selected.isEmpty
                    ? colors.onSurfaceVariant
                    : colors.primary,
              ),
              onSelected: updateFilter,
              itemBuilder: (_) => [
                for (final dir in ['', ...dirs])
                  CheckedPopupMenuItem(
                    value: dir,
                    checked: selected == dir,
                    height: 32,
                    child: Text(
                      folderLabel(dir),
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 6),
          ],
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 220),
                child: _MacPanelSearch(
                  controller: search,
                  hint: '搜索配置',
                  onChanged: updateFilter,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          action('刷新', Icons.refresh_rounded, load, iconOnly: true),
          action(
            '新建配置',
            Icons.add_rounded,
            () => edit(),
            enabled: dirs.contains(confDir),
            iconOnly: width < (english ? 650 : 540),
          ),
          SizedBox(
            height: 16,
            child: VerticalDivider(width: 15, color: colors.outlineVariant),
          ),
          action(
            '检查配置',
            Icons.check_circle_outline_rounded,
            () => validate(false),
            enabled: canValidate,
            iconOnly: width < (english ? 565 : 450),
          ),
          const SizedBox(width: 6),
          action(
            '检查并重载',
            Icons.restart_alt_rounded,
            () => validate(true),
            enabled: canValidate,
            primary: true,
            iconOnly: width < (english ? 380 : 320),
          ),
        ],
      ),
    );
  }

  Widget fileRow(
    BuildContext context,
    String dir,
    _NginxFile file,
    bool wide,
    bool stripe,
  ) {
    final colors = Theme.of(context).colorScheme;
    final path = '$dir/${file.name}';
    final size = _formatSize(file.bytes);
    final time = file.modified == null
        ? '—'
        : DateTime.fromMillisecondsSinceEpoch(file.modified! * 1000)
              .toString()
              .substring(0, 16);
    final info = [size, time].where((s) => s != '—').join('  ·  ');
    final details = TextStyle(fontSize: 11.5, color: colors.onSurfaceVariant);
    final label = Text(
      file.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
    );
    return Material(
      color: stripe ? colors.surfaceContainerLow : Colors.transparent,
      borderRadius: BorderRadius.circular(7),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: busy ? null : () => run(() => edit(path)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 6, 7),
          child: Row(
            children: [
              Image.asset(
                'assets/macos-icons/config.png',
                width: 28,
                height: 28,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Tooltip(
                  message: '/$path',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      label,
                      if (!wide && info.isNotEmpty)
                        Text(
                          info,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: details,
                        ),
                    ],
                  ),
                ),
              ),
              if (wide) ...[
                SizedBox(
                  width: 84,
                  child: Text(
                    size,
                    style: details,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                SizedBox(
                  width: 150,
                  child: Text(
                    time,
                    style: details,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              IconButton(
                tooltip: '${_ui(context, '删除')} ${file.name}',
                icon: const Icon(Icons.delete_outline_rounded, size: 16),
                onPressed: busy ? null : () => run(() => remove(path)),
              ),
              const SizedBox(width: 5),
              Icon(
                Icons.chevron_right_rounded,
                size: 17,
                color: colors.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget files(BuildContext context, double width) {
    final colors = Theme.of(context).colorScheme;
    final query = search.text.trim().toLowerCase();
    final matching = {
      for (final entry in groups.entries)
        if (selected.isEmpty || selected == entry.key)
          entry.key: query.isEmpty
              ? entry.value
              : entry.value
                    .where((f) => f.name.toLowerCase().contains(query))
                    .toList(),
    };
    final count = matching.values.fold<int>(0, (n, list) => n + list.length);
    final wide = width >= 550;
    return Column(
      children: [
        Expanded(
          child: count == 0
              ? Center(
                  child: _UiLabel(
                    busy
                        ? '读取中…'
                        : query.isNotEmpty
                        ? '没有匹配的配置文件'
                        : '无可显示的配置文件',
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                )
              : CustomScrollView(
                  controller: scroll,
                  slivers: [
                    for (final group in matching.entries)
                      if (group.value.isNotEmpty || query.isEmpty) ...[
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(20, 16, 14, 6),
                            child: Row(
                              children: [
                                Image.asset(
                                  'assets/macos-icons/folder.png',
                                  width: 18,
                                  height: 18,
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Text(
                                    '/${group.key}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (group.value.isEmpty)
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(45, 4, 12, 6),
                              child: _UiLabel(
                                '无可显示的配置文件',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                            ),
                          )
                        else
                          SliverPadding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            sliver: SliverList.builder(
                              itemCount: group.value.length,
                              itemBuilder: (_, i) => fileRow(
                                context,
                                group.key,
                                group.value[i],
                                wide,
                                i.isOdd,
                              ),
                            ),
                          ),
                      ],
                    const SliverToBoxAdapter(child: SizedBox(height: 12)),
                  ],
                ),
        ),
        Container(
          height: 29,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: colors.outlineVariant)),
          ),
          child: Text(
            _english(context)
                ? '$count ${count == 1 ? 'file' : 'files'}'
                : '$count 个配置文件',
            style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
          ),
        ),
      ],
    );
  }

  Future<void> copyResult(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: _UiLabel('结果已复制')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('复制失败：$error')));
      }
    }
  }

  Widget feedbackPanel(BuildContext context, double height) {
    final colors = Theme.of(context).colorScheme;
    final result = note!;
    final label = _ui(context, result.title);
    final output = [
      label,
      if (result.detail.isNotEmpty) result.detail,
    ].join('\n');
    // Keep live output out of SelectableText on macOS (Flutter AX bridge).
    return Container(
      color: colors.surfaceContainerLow,
      padding: const EdgeInsets.fromLTRB(14, 4, 10, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 6, right: 8),
            child: Icon(
              result.failed ? Icons.error_outline : Icons.check_circle_rounded,
              size: 17,
              color: result.failed ? colors.error : const Color(0xff2caf58),
            ),
          ),
          Expanded(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: min(height * .31, 150)),
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Text(
                        label,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (result.detail.isNotEmpty)
                      Text(
                        result.detail,
                        style: TextStyle(
                          fontSize: 12,
                          fontFamily: 'monospace',
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: _ui(context, '复制结果'),
            icon: const Icon(Icons.copy_rounded, size: 15),
            onPressed: () => copyResult(output),
          ),
          IconButton(
            tooltip: _ui(context, '关闭结果'),
            icon: const Icon(Icons.close_rounded, size: 16),
            onPressed: () => setState(() => note = null),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _MacPanelBody(
    child: LayoutBuilder(
      builder: (context, bounds) {
        if (problem != null) {
          return problem!.view(
            context,
            widget.api,
            busy ? null : () => run(load),
          );
        }
        final hasSidebar = bounds.maxWidth >= 650;
        final sidebarWidth = hasSidebar ? 190.0 : 0.0;
        final width = bounds.maxWidth - sidebarWidth;
        return Row(
          children: [
            if (hasSidebar)
              SizedBox(width: sidebarWidth, child: sidebar(context)),
            Expanded(
              child: Column(
                children: [
                  toolbar(context, width, hasSidebar),
                  if (busy) const LinearProgressIndicator(minHeight: 2),
                  if (note != null) feedbackPanel(context, bounds.maxHeight),
                  Expanded(child: files(context, width)),
                ],
              ),
            ),
          ],
        );
      },
    ),
  );
}

class _NginxEditor extends StatefulWidget {
  const _NginxEditor({
    required this.api,
    required this.confDir,
    this.path,
    this.bytes,
    required this.text,
  });
  final ServerApi api;
  final String confDir;
  final String? path;
  final String text;
  final Uint8List? bytes;
  @override
  State<_NginxEditor> createState() => _NginxEditorState();
}

/// Nginx 配置编辑器：复用 mac 窗体 + 代码编辑器（nginx 语法高亮）。
/// 新建时在上方填文件名，保存走 upload；编辑 / 追加走 edit。
class _NginxEditorState extends State<_NginxEditor> {
  final filename = TextEditingController();
  late List<int> savedBytes = widget.bytes ?? [];
  late String? savedPath = widget.path;

  @override
  void initState() {
    super.initState();
    // 标题和底部路径跟随文件名输入。
    filename.addListener(_refresh);
  }

  @override
  void dispose() {
    filename.removeListener(_refresh);
    filename.dispose();
    super.dispose();
  }

  void _refresh() => setState(() {});

  String get _target {
    final entered = filename.text.trim();
    if (entered.isEmpty) return _ui(context, '（填写文件名）');
    return entered.endsWith('.conf') ? entered : '$entered.conf';
  }

  Future<void> save(String text, bool append) async {
    final bytes = utf8.encode(text);
    if (savedPath == null) {
      var name = filename.text.trim();
      if (name.isEmpty ||
          name.startsWith('.') ||
          name.contains(RegExp(r'[/\\\x00]'))) {
        throw const FormatException('请输入单个配置文件名');
      }
      if (!name.endsWith('.conf')) name += '.conf';
      await widget.api.call({
        'op': 'upload',
        'path': '${widget.confDir}/$name',
        'data': base64Encode(bytes),
      });
      if (mounted) setState(() => savedPath = '${widget.confDir}/$name');
      savedBytes = bytes;
      return;
    }
    await widget.api.call({
      'op': 'edit',
      'path': savedPath,
      'original': sha256.convert(savedBytes).toString(),
      'append': append,
      'text': text,
    });
    savedBytes = append ? [...savedBytes, ...bytes] : bytes;
  }

  @override
  Widget build(BuildContext context) {
    final creating = savedPath == null;
    return FileCodeEditorWindow(
      name: creating ? _ui(context, '新建 Nginx 配置') : savedPath!.split('/').last,
      path: creating ? '/${widget.confDir}/$_target' : '/$savedPath',
      initialText: widget.text,
      initialDark: Theme.of(context).brightness == Brightness.dark,
      mode: builtinAllLanguages['nginx'],
      allowAppend: !creating,
      closeOnSave: true,
      onSave: save,
      header: creating
          ? Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
              child: TextField(
                controller: filename,
                autofocus: true,
                style: const TextStyle(fontSize: 13, letterSpacing: 0),
                decoration: InputDecoration(
                  floatingLabelBehavior: FloatingLabelBehavior.always,
                  labelStyle: const TextStyle(fontSize: 13),
                  prefixStyle: const TextStyle(fontSize: 13),
                  prefixIcon: Image.asset(
                    'assets/macos-icons/folder.png',
                    width: 18,
                    height: 18,
                  ),
                  prefixIconConstraints: const BoxConstraints.tightFor(
                    width: 34,
                    height: 18,
                  ),
                  prefixText: '/${widget.confDir}/',
                  labelText: _ui(context, '文件名'),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    vertical: 11,
                    horizontal: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(7),
                    borderSide: const BorderSide(
                      color: _settingsBlue,
                      width: 1.5,
                    ),
                  ),
                ),
              ),
            )
          : null,
    );
  }
}
