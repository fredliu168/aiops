part of 'main.dart';

/// Owned by the desktop, so closing Settings or switching servers does not
/// implicitly start or stop the local MCP listener.
class _LocalMcpController extends ChangeNotifier {
  _LocalMcpController({required this.context, required this.active});
  final BuildContext? Function() context;
  final _SshWorkspace? Function() active;
  static const _storageKey = 'xingxun.local-mcp.v1';
  late final server = LocalMcpServer(
    targets: _targets,
    confirm: _confirm,
    execute: _execute,
  );
  List<SshProfile> profiles = [];
  final _clients = <ssh.SSHClient>{};
  DialogRoute<bool>? _approval;
  Map<String, bool> _grants = {};
  String? _token;
  bool loaded = false, busy = false;
  final _closed = Completer<void>();
  bool get _disposed => _closed.isCompleted;
  Timer? _approvalTimeout;
  String? error;
  bool get hasKey => _token != null;
  String get preview =>
      '${_token!.substring(0, 10)}…${_token!.substring(_token!.length - 4)}';
  bool? permission(SshProfile p) => _grants[p._mcpId];

  List<LocalMcpTarget> _targets() => [
    if (!busy && !_disposed)
      for (final p in profiles)
        if (permission(p) case final bool writable)
          LocalMcpTarget(p._mcpId, p.label, writable: writable),
  ];

  void updateProfiles(List<SshProfile> rows) {
    _invalidate();
    profiles = rows;
    _prune();
    notifyListeners();
  }

  void _prune() {
    final ids = profiles.map((p) => p._mcpId).toSet();
    _grants.removeWhere((id, _) => !ids.contains(id));
  }

  void _invalidate() {
    server.invalidate();
    for (final client in _clients) {
      client.close();
    }
    final route = _approval;
    if (route != null && route.isActive && !_disposed) {
      route.navigator?.removeRoute(route);
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (busy || _disposed) return;
    busy = true;
    error = null;
    notifyListeners();
    try {
      await action();
    } on SocketException {
      error = 'port';
    } catch (_) {
      error = 'storage';
      _invalidate();
      await server.stop();
    } finally {
      busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> load() async {
    if (loaded || busy || _disposed) return;
    await _run(() async {
      // A pending OS keychain prompt must not outlive this desktop.
      final saved = await Future.any<String?>([
        _secureStorage.read(key: _storageKey),
        _closed.future.then((_) => null),
      ]).timeout(const Duration(seconds: 30));
      if (_disposed) return;
      if (saved != null) {
        final data = jsonDecode(saved) as Map;
        final key = data['key'] as String?;
        if (key != null &&
            !RegExp(r'^xxssh_[A-Za-z0-9_-]{43}$').hasMatch(key)) {
          throw const FormatException('Invalid local MCP key');
        }
        _token = key;
        _grants = Map<String, bool>.from(data['grants'] as Map);
        _prune();
      }
      loaded = true;
    });
  }

  Future<void> _save(String? key, Map<String, bool> grants) => _run(() async {
    _invalidate();
    if (key == null) await server.stop();
    await _secureStorage.write(
      key: _storageKey,
      value: jsonEncode({'key': key, 'grants': grants}),
    );
    if (_disposed) return;
    _token = key;
    _grants = grants;
    _prune();
    if (key != null && server.running) server.setToken(key);
  });

  Future<void> generate() {
    final random = Random.secure();
    final bytes = List.generate(32, (_) => random.nextInt(256));
    return _save(
      'xxssh_${base64UrlEncode(bytes).replaceAll('=', '')}',
      _grants,
    );
  }

  Future<void> deleteKey() => _save(null, _grants);

  Future<void> allow(SshProfile profile, bool? writable) async {
    final next = {..._grants};
    if (writable == null) {
      next.remove(profile._mcpId);
    } else {
      next[profile._mcpId] = writable;
    }
    await _save(_token, next);
  }

  Future<void> toggle(bool enable) => _run(() async {
    if (enable && hasKey) {
      await server.start(_token!);
    } else {
      _invalidate();
      await server.stop();
    }
  });

  Future<void> copy() async {
    if (!hasKey || busy || _disposed) return;
    final config = _mcpConfig('xingxun-ssh', server.endpoint, 'Bearer $_token');
    await Clipboard.setData(ClipboardData(text: config));
  }

  Future<bool> _confirm(
    LocalMcpTarget target,
    String tool,
    McpParams args,
  ) async {
    final ctx = context();
    if (ctx == null || _disposed || _approval != null) return false;
    final en = _english(ctx);
    final navigator = Navigator.of(ctx, rootNavigator: true);
    final action = switch (tool) {
      'read_file' =>
        en ? 'Send file contents to the MCP client' : '将文件内容发送给 MCP 调用方',
      'write_file' when args.containsKey('sha256') =>
        en ? 'Overwrite file' : '覆盖现有文件',
      'write_file' => en ? 'Create file' : '创建文件',
      'delete_file' => en ? 'Permanently delete file' : '永久删除文件',
      'execute_command' =>
        en
            ? 'Run a command with this SSH account’s privileges'
            : '以此 SSH 账号的权限执行命令',
      'nginx_reload' => en ? 'Test and reload Nginx' : '检查并重载 Nginx',
      'docker_container' => en ? 'Change container state' : '变更容器状态',
      _ => null,
    };
    if (action == null) return false;
    // Keep control characters and bidirectional overrides visible in the review.
    final details = const JsonEncoder.withIndent('  ')
        .convert({...args}..remove('server_id'))
        .replaceAllMapped(
          RegExp(r'[\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]'),
          (match) => '\\u${match[0]!.codeUnitAt(0).toRadixString(16)}',
        );
    final route = DialogRoute<bool>(
      context: ctx,
      builder: (dialog) => AlertDialog(
        title: Text(en ? 'Confirm MCP request' : '确认 MCP 操作'),
        content: SizedBox(
          width: 510,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  target.label,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text(
                  en
                      ? 'Review the exact request. It expires in 60 seconds.'
                      : '请核对目标主机和本次请求。60 秒内未确认将自动拒绝。',
                ),
                const SizedBox(height: 12),
                Text(
                  action,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                SelectableText(
                  '$tool\n$details',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(en ? 'Deny' : '拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(en ? 'Allow once' : '仅允许本次'),
          ),
        ],
      ),
    );
    _approval = route;
    _approvalTimeout = Timer(const Duration(seconds: 60), () {
      if (route.isActive) navigator.removeRoute(route);
    });
    try {
      return await navigator.push(route) == true;
    } finally {
      _approvalTimeout?.cancel();
      _approvalTimeout = null;
      _approval = null;
    }
  }

  Future<dynamic> _execute(
    LocalMcpTarget target,
    McpParams operation,
    bool Function() valid,
  ) async {
    final profile = profiles.firstWhere((p) => p._mcpId == target.id);
    final current = active();
    if (current != null && current.sourceId == target.id) {
      return current.call(operation, authorized: valid);
    }
    final prefs = await SharedPreferences.getInstance();
    final known = prefs.getString(
      'ssh.hostkey.${profile.host}:${profile.port}',
    );
    if (known == null || known.isEmpty) {
      throw const LocalMcpError(
        'Connect in Xingxun first to verify the SSH host fingerprint.',
      );
    }
    var password = await profile._readPassword();
    if (password == null || password.isEmpty) {
      throw const LocalMcpError(
        'Connect in Xingxun first or save this SSH password locally.',
      );
    }
    if (!valid()) throw const LocalMcpError('Access revoked.');
    final socket = await ssh.SSHSocket.connect(
      profile.host,
      profile.port,
      timeout: const Duration(seconds: 10),
    );
    _SshWorkspace? workspace;
    ssh.SSHClient? client;
    var mismatch = false;
    try {
      if (!valid()) throw const LocalMcpError('Access revoked.');
      client = ssh.SSHClient(
        socket,
        username: profile.user,
        handshakeTimeout: const Duration(seconds: 15),
        authTimeout: const Duration(seconds: 20),
        onVerifyHostKey: (type, bytes) {
          mismatch = utf8.decode(bytes) != known;
          return !mismatch && valid();
        },
        onPasswordRequest: () {
          final secret = password;
          password = null;
          return valid() ? secret : null;
        },
      );
      _clients.add(client);
      await client.authenticated;
      password = null;
      if (!valid()) throw const LocalMcpError('Access revoked.');
      workspace = _SshWorkspace(profile, client);
      return await workspace.call(operation, authorized: valid);
    } catch (_) {
      if (mismatch) {
        throw const LocalMcpError(
          'SSH host fingerprint changed. Connection blocked.',
        );
      }
      rethrow;
    } finally {
      _clients.remove(client);
      if (workspace != null) {
        workspace.close();
      } else if (client != null) {
        client.close();
      } else {
        socket.destroy();
      }
    }
  }

  @override
  void dispose() {
    _closed.complete();
    _approvalTimeout?.cancel();
    _invalidate();
    unawaited(server.stop());
    super.dispose();
  }
}
