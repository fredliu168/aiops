part of 'main.dart';

/// MCP（AI 访问）密钥管理。密钥只能通过已加密的管理通道设置，明文只在
/// 生成或重置时显示一次；服务端只保存 SHA-256 摘要。
class McpAccessDialog extends StatefulWidget {
  const McpAccessDialog({
    super.key,
    required this.server,
    required ServerApi api,
  }) : api = api,
       inline = false;
  const McpAccessDialog._inline({required this.server, required this.api})
    : inline = true;

  final bool inline;

  final ServerProfile server;
  final ServerApi? api;

  @override
  State<McpAccessDialog> createState() => _McpAccessDialogState();
}

class _McpAccessDialogState extends State<McpAccessDialog> {
  static const _expiryOptions = <int, String>{
    -1: '永不过期',
    3600: '1 小时',
    86400: '24 小时',
    604800: '7 天',
    2592000: '30 天',
    7776000: '90 天',
  };

  Map<String, dynamic>? _status;
  String? _newKey;
  String? _error;
  bool _loading = true;
  bool _busy = false;
  bool _custom = false;
  int _expiry = 86400;
  final _customKey = TextEditingController();

  @override
  void initState() {
    super.initState();
    if (widget.api != null) _refresh();
  }

  @override
  void dispose() {
    _customKey.dispose();
    super.dispose();
  }

  String _message(Object error) =>
      error.toString().replaceFirst('Bad state: ', '');

  void _notice(String text) {
    scaffoldMessengerKey.currentState?.showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _refresh() async {
    try {
      final data = await widget.api!.call({'op': 'mcpkeystatus'});
      if (!mounted) return;
      setState(() {
        _status = (data as Map).cast<String, dynamic>();
        _loading = false;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _message(error);
      });
    }
  }

  Future<void> _run(Map<String, Object?> operation) async {
    setState(() => _busy = true);
    try {
      final data = (await widget.api!.call(operation) as Map)
          .cast<String, dynamic>();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = null;
        if (data['key'] is String) {
          _newKey = data['key'] as String;
          _customKey.clear();
          _custom = false;
        }
        if (data['status'] is Map) {
          _status = (data['status'] as Map).cast<String, dynamic>();
        } else if (data.containsKey('configured')) {
          _status = data;
        }
        if (_status?['configured'] == false) _newKey = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _message(error);
      });
    }
  }

  Map<String, Object?> _withExpiry(Map<String, Object?> operation) {
    if (_expiry > 0) operation['expires_in'] = _expiry;
    return operation;
  }

  Future<bool> _confirm(String title, String message) async {
    final result = await showMacDialog<bool>(
      context: context,
      builder: (context) => MacDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const _UiLabel('确定'),
          ),
        ],
      ),
    );
    return result == true;
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final endpoint = widget.server.endpoint('/mcp').toString();
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _McpGuide(
          endpoint: endpoint,
          accessKey: _busy || _status?['expired'] == true ? null : _newKey,
        ),
        const SizedBox(height: 18),
        const Divider(height: 1),
        const SizedBox(height: 14),
        const _UiLabel(
          'AI 访问密钥（MCP）',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        if (_error != null) ...[
          _errorBox(context, _error!),
          const SizedBox(height: 10),
        ],
        if (widget.api == null)
          const _UiLabel('当前仅预览已保存的地址。请先连接这台服务器，再管理 MCP 密钥。')
        else if (_loading)
          const LinearProgressIndicator()
        else if (_status == null)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.refresh, size: 16),
              label: const _UiLabel('重新读取密钥状态'),
              onPressed: () {
                setState(() => _loading = true);
                _refresh();
              },
            ),
          )
        else if (_status?['configured'] == true)
          ..._configured(context)
        else
          ..._unconfigured(context),
        if (_newKey != null) ...[
          const SizedBox(height: 12),
          _newKeyBox(context, dark, _newKey!),
        ],
      ],
    );
    if (widget.inline) return content;
    return MacDialog(
      title: const _UiLabel('MCP 接入'),
      width: 680,
      content: content,
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const _UiLabel('关闭'),
        ),
      ],
    );
  }

  Widget _errorBox(BuildContext context, String message) {
    final color = Theme.of(context).colorScheme.error;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(message, style: TextStyle(color: color, fontSize: 12.5)),
    );
  }

  List<Widget> _configured(BuildContext context) {
    final status = _status!;
    final expired = status['expired'] == true;
    final expiresAt = status['expires_at'] as int?;
    return [
      Row(
        children: [
          Icon(
            expired ? Icons.error_outline : Icons.check_circle_outline,
            size: 17,
            color: expired ? Theme.of(context).colorScheme.error : green,
          ),
          const SizedBox(width: 6),
          Text(
            expired
                ? _ui(context, '密钥已过期，AI 目前无法访问')
                : _ui(context, 'AI 可以使用此密钥访问服务器'),
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ],
      ),
      const SizedBox(height: 8),
      _line(context, '密钥', '${status['preview'] ?? '—'}'),
      _line(context, '创建时间', _mcpTime(status['created_at'] as int?)),
      _line(
        context,
        '有效期',
        expiresAt == null
            ? _ui(context, '永不过期')
            : '${_mcpTime(expiresAt)}${expired ? _ui(context, '（已过期）') : ''}',
      ),
      _line(context, '最近使用', _mcpTime(status['last_used_at'] as int?)),
      const SizedBox(height: 10),
      _expiryPicker(context),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          FilledButton.tonalIcon(
            onPressed: _busy
                ? null
                : () async {
                    final ok = await _confirm(
                      _ui(context, '重置访问密钥？'),
                      _ui(context, '旧密钥会立即失效，正在使用它的 AI 客户端需要更新配置。'),
                    );
                    if (ok) await _run(_withExpiry({'op': 'mcpkeyreset'}));
                  },
            icon: const Icon(Icons.autorenew, size: 17),
            label: const _UiLabel('重置密钥'),
          ),
          OutlinedButton.icon(
            onPressed: _busy
                ? null
                : () => _run(_withExpiry({'op': 'mcpkeyexpiry'})),
            icon: const Icon(Icons.schedule_outlined, size: 17),
            label: const _UiLabel('应用有效期'),
          ),
          TextButton.icon(
            onPressed: _busy
                ? null
                : () async {
                    final ok = await _confirm(
                      _ui(context, '删除访问密钥？'),
                      _ui(context, '删除后所有使用该密钥的 AI 请求都会被拒绝，可以随时重新生成。'),
                    );
                    if (!ok) return;
                    await _run({'op': 'mcpkeydelete'});
                  },
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            icon: const Icon(Icons.delete_outline, size: 17),
            label: const _UiLabel('删除密钥'),
          ),
        ],
      ),
    ];
  }

  List<Widget> _unconfigured(BuildContext context) {
    return [
      Text(_ui(context, '尚未设置 MCP 访问密钥。配置后，AI 客户端可以通过这个密钥上传下载文件、执行命令和控制容器。')),
      const SizedBox(height: 12),
      _expiryPicker(context),
      const SizedBox(height: 10),
      Row(
        children: [
          FilledButton.icon(
            onPressed: _busy
                ? null
                : () => _run(_withExpiry({'op': 'mcpkeyset'})),
            icon: const Icon(Icons.key_outlined, size: 17),
            label: const _UiLabel('生成访问密钥'),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: _busy ? null : () => setState(() => _custom = !_custom),
            child: _UiLabel(_custom ? '收起自定义密钥' : '使用自定义密钥'),
          ),
        ],
      ),
      if (_custom) ...[
        const SizedBox(height: 10),
        TextField(
          controller: _customKey,
          obscureText: false,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
          decoration: InputDecoration(
            labelText: _ui(context, '自定义密钥（至少 32 个字符）'),
            helperText: _ui(context, '可打印 ASCII，不能包含空格'),
            border: const OutlineInputBorder(),
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        FilledButton.tonal(
          onPressed: _busy
              ? null
              : () {
                  final key = _customKey.text.trim();
                  if (key.isEmpty) {
                    _notice(_ui(context, '请先输入自定义密钥'));
                    return;
                  }
                  _run(_withExpiry({'op': 'mcpkeyset', 'key': key}));
                },
          child: const _UiLabel('保存自定义密钥'),
        ),
      ],
    ];
  }

  Widget _line(BuildContext context, String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 76,
          child: Text(
            _ui(context, label),
            style: const TextStyle(color: muted, fontSize: 12.5),
          ),
        ),
        Expanded(child: Text(value, style: const TextStyle(fontSize: 12.5))),
      ],
    ),
  );

  Widget _expiryPicker(BuildContext context) => Row(
    children: [
      Text(_ui(context, '有效期'), style: const TextStyle(fontSize: 12.5)),
      const SizedBox(width: 8),
      DropdownButton<int>(
        value: _expiry,
        isDense: true,
        items: [
          for (final entry in _expiryOptions.entries)
            DropdownMenuItem(
              value: entry.key,
              child: Text(_ui(context, entry.value)),
            ),
        ],
        onChanged: _busy
            ? null
            : (value) {
                if (value != null) setState(() => _expiry = value);
              },
      ),
    ],
  );

  Widget _newKeyBox(BuildContext context, bool dark, String key) {
    final background = dark ? Colors.white.withValues(alpha: .08) : paleBlue;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: brandBlue.withValues(alpha: .35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  _ui(context, '完整密钥只显示这一次，请立即复制保存。'),
                  style: const TextStyle(fontSize: 11.5, color: muted),
                ),
              ),
              _McpCopyButton(text: key, label: '复制密钥'),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            key,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
          ),
        ],
      ),
    );
  }
}

/// Use only the explicitly issued MCP key. The management secret and key
/// preview cannot be used for MCP authentication.
class _McpGuide extends StatefulWidget {
  const _McpGuide({required this.endpoint, required this.accessKey});
  final String endpoint;
  final String? accessKey;

  @override
  State<_McpGuide> createState() => _McpGuideState();
}

class _McpGuideState extends State<_McpGuide> {
  bool command = false;
  bool expanded = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final endpoint = widget.endpoint;
    final hasKey = widget.accessKey != null;
    final bearer = 'Bearer ${widget.accessKey ?? '<MCP_KEY>'}';
    final powerShell = defaultTargetPlatform == TargetPlatform.windows;
    String quote(String value) =>
        powerShell ? "'${value.replaceAll("'", "''")}'" : shellQuote(value);
    final snippet = command
        ? 'claude mcp add --transport http xingxun ${quote(endpoint)} '
              '--header ${quote('Authorization: $bearer')}'
        : const JsonEncoder.withIndent('  ').convert({
            'mcpServers': {
              'xingxun': {
                'type': 'http',
                'url': endpoint,
                'headers': {'Authorization': bearer},
              },
            },
          });
    const title = TextStyle(fontSize: 15, fontWeight: FontWeight.w600);
    const mono = TextStyle(
      fontFamily: 'monospace',
      fontSize: 12.5,
      height: 1.45,
    );
    final detail = TextStyle(
      fontSize: 12.5,
      height: 1.55,
      color: colors.onSurfaceVariant,
    );
    final steps = _ui(
      context,
      '在 AI 客户端添加 MCP 服务器，选择 Streamable HTTP，粘贴上方地址。设置请求头 Authorization: Bearer <MCP_KEY>。',
    );
    final note = _ui(
      context,
      hasKey
          ? '配置和命令已填入刚生成的密钥，请在关闭窗口前复制保存。'
          : '复制模板后，请将 <MCP_KEY> 替换为你的 MCP 访问密钥。',
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const _UiLabel('MCP 地址', style: title),
            const Spacer(),
            _McpCopyButton(text: endpoint, label: '复制地址'),
          ],
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          decoration: BoxDecoration(
            color: colors.primary.withValues(alpha: .07),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: colors.primary.withValues(alpha: .14)),
          ),
          child: Row(
            children: [
              Icon(Icons.link_rounded, color: colors.primary, size: 18),
              const SizedBox(width: 10),
              Expanded(child: Text(endpoint, style: mono)),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            const _UiLabel('使用方法', style: title),
            const Spacer(),
            _McpCopyButton(text: '$endpoint\n$steps', label: '复制用法'),
          ],
        ),
        Text(steps, style: detail),
        const SizedBox(height: 4),
        Text(
          note,
          style: detail.copyWith(
            color: hasKey ? colors.primary : colors.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            SegmentedButton<bool>(
              style: const ButtonStyle(visualDensity: VisualDensity.compact),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: false, label: Text('JSON')),
                ButtonSegment(value: true, label: Text('Claude Code')),
              ],
              selected: {command},
              onSelectionChanged: (values) =>
                  setState(() => command = values.first),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton.icon(
                  icon: Icon(
                    expanded ? Icons.expand_less : Icons.expand_more,
                    size: 17,
                  ),
                  onPressed: () => setState(() => expanded = !expanded),
                  label: _UiLabel(expanded ? '收起' : '预览'),
                ),
                _McpCopyButton(
                  text: snippet,
                  label: !hasKey
                      ? '复制模板'
                      : command
                      ? '复制命令'
                      : '复制配置',
                  primary: true,
                ),
              ],
            ),
          ],
        ),
        if (command && powerShell)
          Text(_ui(context, '请在 PowerShell 中运行此命令。'), style: detail),
        if (expanded) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.onSurface.withValues(alpha: .05),
              borderRadius: BorderRadius.circular(8),
            ),
            child: SelectableText(snippet, style: mono),
          ),
        ],
      ],
    );
  }
}

class _McpCopyButton extends StatefulWidget {
  const _McpCopyButton({
    required this.text,
    required this.label,
    this.primary = false,
  });
  final String text;
  final String label;
  final bool primary;

  @override
  State<_McpCopyButton> createState() => _McpCopyButtonState();
}

class _McpCopyButtonState extends State<_McpCopyButton> {
  Timer? reset;
  String? feedback;

  @override
  void didUpdateWidget(_McpCopyButton old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) {
      reset?.cancel();
      feedback = null;
    }
  }

  @override
  void dispose() {
    reset?.cancel();
    super.dispose();
  }

  Future<void> copy() async {
    final text = widget.text;
    var result = '已复制';
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {
      result = '复制失败';
    }
    if (!mounted || text != widget.text) return;
    reset?.cancel();
    setState(() => feedback = result);
    reset = Timer(
      const Duration(seconds: 2),
      () => setState(() => feedback = null),
    );
  }

  @override
  Widget build(BuildContext context) {
    final label = _UiLabel(feedback ?? widget.label);
    final icon = Icon(switch (feedback) {
      '已复制' => Icons.check_rounded,
      '复制失败' => Icons.error_outline,
      _ => Icons.content_copy_rounded,
    }, size: 15);
    return widget.primary
        ? FilledButton.icon(onPressed: copy, icon: icon, label: label)
        : TextButton.icon(onPressed: copy, icon: icon, label: label);
  }
}

String _mcpTime(int? seconds) {
  if (seconds == null || seconds <= 0) return '—';
  final time = DateTime.fromMillisecondsSinceEpoch(seconds * 1000).toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}
