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
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

class _NginxPanel extends StatefulWidget {
  const _NginxPanel({super.key, required this.api});
  final ServerApi api;
  @override
  State<_NginxPanel> createState() => _NginxPanelState();
}

class _NginxPanelState extends State<_NginxPanel> {
  static const dirs = [
    'etc/nginx',
    'etc/nginx/conf.d',
    'etc/nginx/sites-available',
  ];
  Map<String, List<String>> groups = {};
  List<Map<String, dynamic>> nginxTargets = [];
  String? nginxTarget;
  String note = '';
  Map<String, String> hostConfigurationPaths = {};
  bool busy = false;
  @override
  void initState() {
    super.initState();
    run(load);
  }

  Future<void> run(Future<void> Function() task) async {
    if (busy) return;
    setState(() {
      busy = true;
      note = '';
    });
    try {
      await task();
    } catch (e) {
      if (mounted) setState(() => note = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> load() async {
    final found = <String, List<String>>{}, errors = <String>[];
    try {
      final names = await widget.api.call({
        'op': 'hostread',
        'operation': {'action': 'nginx_inventory'},
      });
      final targets = await widget.api.call({
        'op': 'hostread',
        'operation': {'action': 'nginx_targets'},
      });
      final discovered = <String, List<String>>{};
      final paths = <String, String>{};
      for (final entry in names as List) {
        final directory = entry['directory'] as String;
        final name = entry['name'] as String;
        (discovered[directory] ??= []).add(name);
        paths['$directory/$name'] = entry['path'] as String;
      }
      if (mounted)
        setState(() {
          groups = discovered;
          nginxTargets = (targets as List)
              .map((item) => Map<String, dynamic>.from(item as Map))
              .toList();
          if (!nginxTargets.any((item) => item['id'] == nginxTarget)) {
            nginxTarget = nginxTargets.length > 1
                ? nginxTargets[1]['id'] as String
                : 'host';
          }
          hostConfigurationPaths = paths;
          note = '宿主机及容器 Nginx 配置';
        });
      return;
    } catch (_) {
      // Direct-host installations retain the file API.
    }
    for (final dir in dirs) {
      final names = found[dir] = [];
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
                switch (dir) {
                  'etc/nginx' => name == 'nginx.conf',
                  'etc/nginx/conf.d' => name.endsWith('.conf'),
                  _ => true,
                }) {
              names.add(name);
            }
          }
          after = page['next'];
        } while (after != null);
      } catch (e) {
        errors.add('/$dir：$e');
      }
    }
    if (mounted) {
      setState(() {
        groups = found;
        note = errors.join('\n');
      });
    }
  }

  Future<void> edit([String? path]) async {
    Uint8List? bytes;
    if (path != null) {
      if (hostConfigurationPaths.containsKey(path)) {
        final result = await widget.api.call({
          'op': 'hostread',
          'operation': {
            'action': 'nginx_read_path',
            'path': hostConfigurationPaths[path],
          },
        });
        if (!mounted) return;
        final text = result['text'] as String;
        final sourcePath = hostConfigurationPaths[path]!;
        if (sourcePath.startsWith('docker:')) {
          await showMacDialog<void>(
            context: context,
            builder: (context) => MacDialog(
              title: Text(path),
              content: SizedBox(
                width: 720,
                height: 480,
                child: SingleChildScrollView(child: SelectableText(text)),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('关闭'),
                ),
              ],
            ),
          );
          return;
        }
        _openFloatingEditor(
          context,
          (_, _) => _NginxEditor(
            api: widget.api,
            path: path,
            bytes: Uint8List.fromList(utf8.encode(text)),
            text: text,
            hostVersion: result['version'] as String,
            hostPath: result['write_path'] as String? ?? sourcePath,
          ),
          title: path.split('/').last,
          onClosed: (saved) {
            if (saved && mounted) run(load);
          },
        );
        return;
      }
      bytes = base64Decode(
        (await widget.api.call({'op': 'read', 'path': path}))['data'],
      );
    }
    if (!mounted) return;
    final text = bytes == null ? '' : utf8.decode(bytes);
    _openFloatingEditor(
      context,
      (_, _) =>
          _NginxEditor(api: widget.api, path: path, bytes: bytes, text: text),
      title: path?.split('/').last ?? 'Nginx',
      onClosed: (saved) {
        if (saved && mounted) run(load);
      },
    );
  }

  Future<void> remove(String path) async {
    if (!await _confirmNginx(context, '删除配置文件？', '/$path\n删除后无法撤销。', '删除') ||
        !mounted) {
      return;
    }
    await widget.api.call({'op': 'delete', 'path': path, 'recursive': false});
    await load();
  }

  Future<void> validate(bool reload) async {
    if (nginxTarget != null) {
      final operation = <String, Object?>{
        'action': 'nginx_check',
        'target': nginxTarget,
        'reload': reload,
      };
      final approval = await confirmAdministratorOperation(
        context,
        widget.api,
        operation,
      );
      if (approval == null) return;
      final result = await widget.api.executeAdministratorOperation(
        operation,
        approval['approval'] as String,
      );
      if (mounted)
        setState(() {
          note =
              '${reload ? "已检查并重载" : "配置检查通过"}\n${result["result"]["message"]}';
        });
      return;
    }
    if (reload &&
        !await _confirmNginx(
          context,
          '检查并重载 Nginx？',
          '配置检查通过后，将应用到当前服务器上运行的 Nginx。',
          '检查并重载',
        )) {
      return;
    }
    if (!mounted) return;
    final r = await widget.api.call({'op': 'nginxcheck', 'reload': reload});
    if (mounted) {
      setState(
        () =>
            note = '${reload ? "已重载 Nginx" : "配置检查通过"}\n${r["message"] ?? ""}',
      );
    }
  }

  Widget action(String text, IconData icon, Future<void> Function() f) =>
      TextButton.icon(
        onPressed: busy ? null : () => run(f),
        icon: Icon(icon),
        label: Text(text),
      );
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (nginxTargets.isNotEmpty)
        DropdownButton<String>(
          value: nginxTarget,
          items: [
            for (final item in nginxTargets)
              DropdownMenuItem<String>(
                value: item['id'] as String,
                child: Text(item['label'] as String),
              ),
          ],
          onChanged: busy
              ? null
              : (value) => setState(() => nginxTarget = value),
        ),
      Wrap(
        children: [
          action('刷新', Icons.refresh, load),
          action('新建配置', Icons.note_add_outlined, () => edit()),
          action('检查配置', Icons.check_circle_outline, () => validate(false)),
          action('检查并重载', Icons.restart_alt, () => validate(true)),
        ],
      ),
      if (busy) const LinearProgressIndicator(),
      Expanded(
        child: ListView(
          children: [
            if (note.isNotEmpty)
              Padding(
                padding: const EdgeInsets.all(12),
                // On macOS SelectableText exposes a read-only text field here.
                // Updating its value triggers startEditing in the native AX bridge.
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: Text(note)),
                    IconButton(
                      tooltip: _ui(context, '复制结果'),
                      icon: const Icon(Icons.copy_outlined),
                      onPressed: () async {
                        try {
                          await Clipboard.setData(ClipboardData(text: note));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: _UiLabel('结果已复制')),
                            );
                          }
                        } catch (error) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('复制失败：$error')),
                            );
                          }
                        }
                      },
                    ),
                  ],
                ),
              ),
            for (final group in groups.entries)
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text('/${group.key}'),
                    ),
                    if (group.value.isEmpty)
                      const Padding(
                        padding: EdgeInsets.fromLTRB(18, 0, 18, 12),
                        child: _UiLabel('无可显示的配置文件'),
                      ),
                    for (final name in group.value)
                      ListTile(
                        leading: const Icon(Icons.tune),
                        title: Text(name),
                        onTap: busy
                            ? null
                            : () => run(() => edit('${group.key}/$name')),
                        trailing: IconButton(
                          tooltip: '删除 $name',
                          icon: const Icon(Icons.delete_outline),
                          onPressed: busy
                              ? null
                              : () => run(() => remove('${group.key}/$name')),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    ],
  );
}

class _NginxEditor extends StatefulWidget {
  const _NginxEditor({
    required this.api,
    this.path,
    this.bytes,
    required this.text,
    this.hostVersion,
    this.hostPath,
  });
  final String? hostVersion;
  final String? hostPath;
  final ServerApi api;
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
  late String? hostVersion = widget.hostVersion;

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
    if (entered.isEmpty) return '（填写文件名）';
    return entered.endsWith('.conf') ? entered : '$entered.conf';
  }

  Future<void> save(String text, bool append) async {
    final bytes = utf8.encode(text);
    if (hostVersion != null) {
      final content = append ? utf8.decode(savedBytes) + text : text;
      final operation = <String, Object?>{
        'action': widget.hostPath == null ? 'nginx_save_reload' : 'file_save',
        if (widget.hostPath != null) 'path': widget.hostPath,
        'name': savedPath!.split('/').last,
        'version': hostVersion,
        'text': content,
      };
      final approval = await confirmAdministratorOperation(
        context,
        widget.api,
        operation,
      );
      if (approval == null) throw StateError('操作已取消');
      await widget.api.executeAdministratorOperation(
        operation,
        approval['approval'] as String,
      );
      savedBytes = utf8.encode(content);
      hostVersion = sha256.convert(savedBytes).toString();
      return;
    }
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
        'path': 'etc/nginx/conf.d/$name',
        'data': base64Encode(bytes),
      });
      if (mounted) setState(() => savedPath = 'etc/nginx/conf.d/$name');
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
      name: creating ? '新建 Nginx 配置' : savedPath!.split('/').last,
      path: creating ? '/etc/nginx/conf.d/$_target' : '/$savedPath',
      initialText: widget.text,
      mode: builtinAllLanguages['nginx'],
      allowAppend: !creating,
      closeOnSave: true,
      onSave: save,
      header: creating
          ? Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: TextField(
                controller: filename,
                autofocus: true,
                decoration: InputDecoration(
                  prefixText: '/etc/nginx/conf.d/',
                  labelText: _ui(context, '文件名'),
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            )
          : null,
    );
  }
}
