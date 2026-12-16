part of 'main.dart';

/// MCP（AI 访问）密钥管理。密钥只能通过已加密的管理通道设置，明文只在
/// 生成或重置时显示一次；服务端只保存 SHA-256 摘要。
class McpAccessDialog extends StatefulWidget {
  const McpAccessDialog({super.key, required this.server, required this.api});

  final ServerProfile server;
  final ServerApi api;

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
    _refresh();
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
      final data = await widget.api.call({'op': 'mcpkeystatus'});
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
      final data = (await widget.api.call(operation) as Map)
          .cast<String, dynamic>();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = null;
        if (data['key'] is String) _newKey = data['key'] as String;
        if (data['status'] is Map) {
          _status = (data['status'] as Map).cast<String, dynamic>();
        }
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

  Future<void> _copy(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) _notice(label);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return MacDialog(
      title: const _UiLabel('AI 访问密钥（MCP）'),
      width: 640,
      content: _loading
          ? const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: CircularProgressIndicator()),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_error != null) ...[
                  _errorBox(context, _error!),
                  const SizedBox(height: 12),
                ],
                _endpointRow(context, dark),
                const SizedBox(height: 14),
                if (_status?['configured'] == true)
                  ..._configured(context, dark)
                else
                  ..._unconfigured(context),
                if (_newKey != null) ...[
                  const SizedBox(height: 14),
                  _newKeyBox(context, dark, _newKey!),
                ],
                const SizedBox(height: 16),
                _snippetBox(context, dark, _newKey),
              ],
            ),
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

  Widget _endpointRow(BuildContext context, bool dark) {
    final endpoint = '${widget.server.origin}/mcp';
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      decoration: BoxDecoration(
        color: dark ? Colors.white.withValues(alpha: .06) : paleBlue,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          const Icon(Icons.link, size: 16),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              endpoint,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: _ui(context, '复制端点'),
            onPressed: () => _copy(endpoint, _ui(context, '端点已复制')),
            icon: const Icon(Icons.copy_all_outlined, size: 17),
          ),
        ],
      ),
    );
  }

  List<Widget> _configured(BuildContext context, bool dark) {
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
                    if (mounted) setState(() => _newKey = null);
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
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: _ui(context, '复制密钥'),
                onPressed: () => _copy(key, _ui(context, '密钥已复制')),
                icon: const Icon(Icons.copy_all_outlined, size: 17),
              ),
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

  Widget _snippetBox(BuildContext context, bool dark, String? key) {
    final snippet =
        '{\n'
        '  "mcpServers": {\n'
        '    "xingxun": {\n'
        '      "type": "http",\n'
        '      "url": "${widget.server.origin}/mcp",\n'
        '      "headers": {"Authorization": "Bearer ${key ?? '<密钥>'}"}\n'
        '    }\n'
        '  }\n'
        '}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                _ui(context, '客户端配置示例（Claude Code / Cursor）'),
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: () => _copy(snippet, _ui(context, '配置已复制')),
              icon: const Icon(Icons.copy_all_outlined, size: 16),
              label: const _UiLabel('复制配置'),
            ),
          ],
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: dark
                ? Colors.black.withValues(alpha: .25)
                : const Color(0xFFF1F3F7),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            snippet,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          _ui(context, '密钥等同于服务器管理权限。请只交给可信的 AI 客户端，并设置合理的有效期；不再使用时删除或重置。'),
          style: const TextStyle(fontSize: 11.5, color: muted),
        ),
      ],
    );
  }
}

String _mcpTime(int? seconds) {
  if (seconds == null || seconds <= 0) return '—';
  final time = DateTime.fromMillisecondsSinceEpoch(seconds * 1000).toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}
