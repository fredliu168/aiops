part of 'main.dart';

/// Only the role API receives the short-lived session. File, Terminal and MCP
/// requests keep their existing credentials and never inherit this token.
class _AdminSession {
  _AdminSession(this.api, this.username, this._token, this.expiresAt);

  final ServerApi api;
  final String username;
  final String _token;
  final DateTime expiresAt;
  final _ended = Completer<void>();

  bool get expired => !DateTime.now().isBefore(expiresAt);

  static Future<_AdminSession> login(
    ServerApi api,
    String username,
    String password,
  ) async {
    final reply = await api
        .call({
          'op': 'admin',
          'request': {
            'action': 'login',
            'username': username,
            'password': password,
          },
        })
        .timeout(const Duration(seconds: 20));
    if (reply is! Map ||
        reply['session'] is! String ||
        (reply['session'] as String).isEmpty) {
      throw StateError('当前服务端不支持账号切换，请升级服务端。');
    }
    final token = reply['session'] as String;
    final name = reply['username'];
    final ttl = reply['expires_in'];
    if (reply['role'] != 'admin' ||
        name is! String ||
        name.trim().isEmpty ||
        ttl is! int ||
        ttl <= 0) {
      // Older servers can return a valid ordinary-user session here.
      unawaited(_logout(api, token));
      throw StateError('请使用有效的管理员账号登录。');
    }
    return _AdminSession(
      api,
      name,
      token,
      DateTime.now().add(Duration(seconds: min(ttl, 3600))),
    );
  }

  Future<dynamic> request(String action) async {
    if (expired) throw StateError('管理员会话已过期');
    return api
        .call({
          'op': 'admin',
          'request': {'action': action, 'session': _token},
        })
        .timeout(const Duration(seconds: 10));
  }

  static Future<bool> _logout(ServerApi api, String token) async {
    try {
      final result = await api
          .call({
            'op': 'admin',
            'request': {'action': 'logout', 'session': token},
          })
          .timeout(const Duration(seconds: 5));
      return result == true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> logout() {
    if (!_ended.isCompleted) _ended.complete();
    return _logout(api, _token);
  }
}

extension _AccountControls on _DesktopHomeState {
  List<MacMenuEntry<VoidCallback>> _accountMenuEntries() {
    final connected = _api != null && _connectingId == null;
    final admin = _administrator != null;
    return [
      MacMenuEntry.item(
        _ui(context, '切换管理员账号'),
        enabled: connected,
        icon: Icons.admin_panel_settings_outlined,
        onSelected: _switchAdministrator,
      ),
      MacMenuEntry.item(
        _ui(context, '切换普通用户'),
        enabled: connected && admin,
        checked: connected && !admin,
        icon: Icons.person_outline,
        onSelected: _switchToOrdinary,
      ),
      MacMenuEntry.item(
        _ui(context, '操作记录'),
        enabled: connected && admin,
        icon: Icons.history,
        onSelected: _showAccountHistory,
      ),
    ];
  }

  Widget _accountButton() {
    final admin = _administrator;
    final colors = Theme.of(context).colorScheme;
    final label = admin == null
        ? _ui(context, '普通用户')
        : '${_ui(context, '管理员')} · ${admin.username}';
    final color = admin == null ? colors.onSurfaceVariant : colors.primary;
    return MacMenuButton<VoidCallback>(
      tooltip: _ui(context, '切换账号'),
      entries: _accountMenuEntries,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              admin == null ? Icons.person_outline : Icons.admin_panel_settings,
              size: 17,
              color: color,
            ),
            const SizedBox(width: 4),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 158),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: color,
                ),
              ),
            ),
            Icon(Icons.expand_more, size: 15, color: color),
          ],
        ),
      ),
    );
  }

  Future<void> _switchAdministrator() async {
    final api = _api;
    final server = _activeServer;
    if (api == null || server == null || _connectingId != null) return;
    final session = await showMacDialog<_AdminSession>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _AdministratorLogin(api: api, server: server),
    );
    if (session == null) return;
    if (!mounted || !identical(api, _api) || session.expired) {
      unawaited(session.logout());
      return;
    }
    final previous = _administrator;
    _adminExpiry?.cancel();
    _updateDesktop(() => _administrator = session);
    _adminExpiry = Timer(session.expiresAt.difference(DateTime.now()), () {
      if (mounted && identical(session, _administrator)) {
        _switchToOrdinary(expired: true);
      }
    });
    if (previous != null) unawaited(previous.logout());
  }

  Future<void> _switchToOrdinary({bool expired = false}) async {
    final previous = _administrator;
    if (previous == null) return;
    _adminExpiry?.cancel();
    _updateDesktop(() => _administrator = null);
    if (expired) _message(_ui(context, '管理员会话已失效，已切换为普通用户。'));
    final revoked = await previous.logout();
    if (!revoked &&
        !expired &&
        mounted &&
        _administrator == null &&
        identical(previous.api, _api)) {
      _message(_ui(context, '已切换为普通用户，服务端未确认注销。'));
    }
  }

  Future<void> _verifyAdministrator() async {
    final session = _administrator;
    if (session == null) return;
    try {
      final current = await session.request('session');
      if (current is Map &&
          current['role'] == 'admin' &&
          current['username'] == session.username &&
          !session.expired) {
        return;
      }
    } catch (_) {
      // On resume an unverified identity is never treated as active.
    }
    if (mounted && identical(session, _administrator)) {
      await _switchToOrdinary(expired: true);
    }
  }

  Future<void> _showAccountHistory() async {
    final session = _administrator;
    if (session == null) return;
    try {
      final records = await session.request('executions') as List;
      if (!mounted || !identical(session, _administrator)) return;
      if (session.expired) {
        await _switchToOrdinary(expired: true);
        return;
      }
      await showMacDialog<void>(
        context: context,
        builder: (dialogContext) => MacDialog(
          width: 540,
          title: const _UiLabel('管理员操作记录'),
          content: FutureBuilder<void>(
            future: session._ended.future,
            builder: (context, state) {
              if (state.connectionState == ConnectionState.done) {
                return const _UiLabel('管理员会话已失效，已切换为普通用户。');
              }
              return records.isEmpty
                  ? const _UiLabel('暂无操作记录')
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final record in records.whereType<Map>())
                          ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(switch (record['action']) {
                              'login' => _ui(context, '登录'),
                              'logout' => _ui(context, '注销'),
                              _ => record['execution_id']?.toString() ?? '—',
                            }),
                            subtitle: Text(_mcpTime(record['created'] as int?)),
                            trailing: Text(
                              record['status'] == 'completed'
                                  ? _ui(context, '已完成')
                                  : record['status']?.toString() ?? '—',
                            ),
                          ),
                      ],
                    );
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const _UiLabel('关闭'),
            ),
          ],
        ),
      );
    } catch (_) {
      if (!mounted || !identical(session, _administrator)) return;
      await _verifyAdministrator();
      if (mounted && identical(session, _administrator)) {
        _message(_ui(context, '读取操作记录失败'));
      }
    }
  }
}

class _AdministratorLogin extends StatefulWidget {
  const _AdministratorLogin({required this.api, required this.server});
  final ServerApi api;
  final ServerProfile server;

  @override
  State<_AdministratorLogin> createState() => _AdministratorLoginState();
}

class _AdministratorLoginState extends State<_AdministratorLogin> {
  final username = TextEditingController();
  final password = TextEditingController();
  bool busy = false;
  String? error;

  @override
  void dispose() {
    username.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> submit() async {
    if (busy) return;
    if (username.text.trim().isEmpty || password.text.isEmpty) {
      setState(() => error = '请输入管理员账号和密码');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final session = await _AdminSession.login(
        widget.api,
        username.text.trim(),
        password.text,
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
        unawaited(session.logout());
        return;
      }
      password.clear();
      Navigator.pop(context, session);
    } catch (failure) {
      if (!mounted) return;
      password.clear();
      final message = failure.toString().replaceFirst('Bad state: ', '');
      setState(() {
        busy = false;
        error = switch (message) {
          '请求格式无效' => '当前服务端不支持账号切换，请升级服务端。',
          _ when failure is TimeoutException => '登录超时，请重试。',
          _ => message,
        };
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final authority = Uri.parse(widget.server.origin).authority;
    final name = widget.server.name;
    return PopScope(
      canPop: !busy,
      child: MacDialog(
        title: const _UiLabel('服务器管理员登录'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              name.isEmpty ? authority : '$name · $authority',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 16),
            TextField(
              controller: username,
              enabled: !busy,
              autofocus: true,
              autocorrect: false,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(labelText: _ui(context, '星巡管理员账号')),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: password,
              enabled: !busy,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => submit(),
              decoration: InputDecoration(labelText: _ui(context, '密码')),
            ),
            if (error != null) ...[
              const SizedBox(height: 10),
              Text(
                _ui(context, error!),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: busy ? null : submit,
            child: _UiLabel(busy ? '认证中…' : '登录'),
          ),
        ],
      ),
    );
  }
}
