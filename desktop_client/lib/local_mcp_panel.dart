part of 'main.dart';

class _LocalMcpPanel extends StatefulWidget {
  const _LocalMcpPanel(this.controller);
  final _LocalMcpController controller;

  @override
  State<_LocalMcpPanel> createState() => _LocalMcpPanelState();
}

class _LocalMcpPanelState extends State<_LocalMcpPanel> {
  _LocalMcpController get mcp => widget.controller;
  String tr(String zh, String en) => _english(context) ? en : zh;
  Timer? _feedback;
  String? _message;

  @override
  void initState() {
    super.initState();
    scheduleMicrotask(widget.controller.load);
  }

  @override
  void dispose() {
    _feedback?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    final success = tr('已复制，配置包含访问密钥', 'Copied, includes the access key');
    final failure = tr('复制失败，请检查剪贴板权限', 'Copy failed. Check clipboard access.');
    String message;
    try {
      await mcp.copy();
      message = success;
    } catch (_) {
      message = failure;
    }
    if (!mounted) return;
    _feedback?.cancel();
    setState(() => _message = message);
    _feedback = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _message = null);
    });
  }

  Future<void> _replace({bool delete = false}) async {
    if (mcp.hasKey) {
      final title = delete
          ? tr('删除本地访问密钥', 'Delete local access key')
          : tr('重新生成访问密钥', 'Regenerate access key');
      final approved = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(
            delete
                ? tr(
                    '本地 MCP 服务将关闭，旧配置立即失效。',
                    'The local MCP service will stop and the previous configuration will expire.',
                  )
                : tr(
                    '旧密钥将立即失效。请重新复制 MCP 配置并更新调用方。',
                    'The previous key will expire immediately. Copy the new configuration to your MCP client.',
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const _UiLabel('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                delete ? tr('删除', 'Delete') : tr('重新生成', 'Regenerate'),
              ),
            ),
          ],
        ),
      );
      if (approved != true || !mounted) return;
    }
    setState(() => _message = null);
    await (delete ? mcp.deleteKey() : mcp.generate());
  }

  Widget _hint(String text, {bool error = false}) {
    final colors = Theme.of(context).colorScheme;
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        height: 1.45,
        color: error ? colors.error : colors.onSurfaceVariant,
      ),
    );
  }

  Widget _card(List<Widget> rows) => Card(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    ),
  );

  Widget _profile(SshProfile p) {
    final permission = mcp.permission(p);
    final title = p.name.isEmpty ? '${p.user}@${p.host}:${p.port}' : p.name;
    final detail = [
      if (p.name.isNotEmpty) '${p.user}@${p.host}:${p.port}',
      if (!p.hasPassword) tr('仅登录期间可用', 'Only available while connected'),
    ].join('  ·  ');
    return _SettingsRow(
      title,
      detail: detail.isEmpty ? null : detail,
      control: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (permission != null)
            AbsorbPointer(
              absorbing: mcp.busy,
              child: _SettingsSegments<bool>(
                choices: {
                  false: tr('只读', 'Read only'),
                  true: tr('读写', 'Read/write'),
                },
                value: permission,
                onChanged: (write) => mcp.allow(p, write),
              ),
            ),
          const SizedBox(width: 8),
          Checkbox(
            semanticLabel: tr('允许访问 ${p.label}', 'Allow access to ${p.label}'),
            value: permission != null,
            onChanged: mcp.busy
                ? null
                : (selected) => mcp.allow(p, selected == true ? false : null),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: mcp,
    builder: (context, _) {
      final running = mcp.server.running;
      final ready = mcp.hasKey && !mcp.busy;
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('本地 MCP 服务', 'Local MCP service'),
                    style: _settingsHeading,
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  Icons.circle,
                  size: 9,
                  color: running
                      ? const Color(0xff22ad72)
                      : Theme.of(context).disabledColor,
                ),
                const SizedBox(width: 6),
                _hint(running ? tr('运行中', 'Running') : tr('已关闭', 'Off')),
              ],
            ),
            const SizedBox(height: 12),
            if (mcp.error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  children: [
                    Expanded(
                      child: _hint(
                        mcp.error == 'port'
                            ? tr(
                                '无法监听 127.0.0.1:18765，请检查端口占用或网络权限后重试。',
                                'Cannot listen on 127.0.0.1:18765. Check the port and network permissions.',
                              )
                            : tr(
                                '无法读取或保存本地 MCP 设置，服务已关闭。请检查本机安全存储权限。',
                                'Local MCP settings unavailable. Service stopped. Check secure storage permissions.',
                              ),
                        error: true,
                      ),
                    ),
                    if (!mcp.loaded)
                      TextButton(
                        onPressed: mcp.load,
                        child: Text(tr('重试', 'Retry')),
                      ),
                  ],
                ),
              ),
            if (!mcp.loaded && mcp.busy) const LinearProgressIndicator(),
            if (mcp.loaded) ...[
              _card([
                _SettingsRow(
                  tr('启用本地 MCP 服务', 'Enable local MCP service'),
                  detail:
                      '${mcp.server.endpoint}\n${tr('仅限本机，重启客户端后默认关闭。', 'This computer only. Off after restarting Xingxun.')}',
                  control: Switch.adaptive(
                    key: const ValueKey('local-mcp-switch'),
                    value: running,
                    onChanged: ready ? mcp.toggle : null,
                  ),
                ),
                const Divider(),
                _SettingsRow(
                  tr('独立访问密钥', 'Access key'),
                  detail: mcp.hasKey
                      ? mcp.preview
                      : tr(
                          '请先生成密钥，再启用服务。',
                          'Generate a key to enable the service.',
                        ),
                  control: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OutlinedButton(
                        onPressed: mcp.busy ? null : () => _replace(),
                        child: Text(
                          mcp.hasKey
                              ? tr('重新生成', 'Regenerate')
                              : tr('生成访问密钥', 'Generate key'),
                        ),
                      ),
                      if (mcp.hasKey)
                        TextButton(
                          onPressed: mcp.busy
                              ? null
                              : () => _replace(delete: true),
                          child: Text(tr('删除', 'Delete')),
                        ),
                    ],
                  ),
                ),
                const Divider(),
                _SettingsRow(
                  tr('MCP 配置', 'MCP configuration'),
                  detail:
                      _message ??
                      tr(
                        '配置含完整密钥，只粘贴到可信客户端。',
                        'Includes the full key. Paste only into a trusted client.',
                      ),
                  control: FilledButton.icon(
                    onPressed: ready ? _copy : null,
                    icon: const Icon(Icons.copy_rounded, size: 15),
                    label: Text(tr('复制 MCP 配置', 'Copy MCP config')),
                  ),
                ),
              ]),
              const SizedBox(height: 18),
              Text(
                tr('允许访问的 SSH 服务器', 'Allowed SSH servers'),
                style: _settingsSubheading,
              ),
              const SizedBox(height: 6),
              _hint(
                tr(
                  '勾选后默认只读。已保存密码并验证过指纹的服务器可自动连接。',
                  'Selected hosts start read-only. Automatic login requires a saved password and a verified host fingerprint.',
                ),
              ),
              const SizedBox(height: 10),
              _card([
                if (mcp.profiles.isEmpty)
                  _SettingsRow(
                    tr('还没有 SSH 服务器', 'No saved SSH servers'),
                    detail: tr(
                      '请先前往「我的服务器」添加 SSH 连接。',
                      'Add an SSH connection in My Servers first.',
                    ),
                  ),
                for (final (index, p) in mcp.profiles.indexed) ...[
                  if (index > 0) const Divider(),
                  _profile(p),
                ],
              ]),
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.verified_user_outlined,
                    size: 17,
                    color: _settingsBlue,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr('高风险操作二次确认', 'Confirm high-risk operations'),
                          style: _settingsSubheading,
                        ),
                        const SizedBox(height: 4),
                        _hint(
                          tr(
                            '读取文件内容、写入或删除文件、执行命令、重载 Nginx 和变更容器状态均需逐次确认。60 秒未确认将拒绝请求。',
                            'Reading file contents, writing or deleting files, running commands, reloading Nginx and changing container state require approval each time. Requests expire after 60 seconds.',
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    },
  );
}
