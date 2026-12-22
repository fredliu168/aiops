part of 'main.dart';

class _SshWorkspace extends ServerApi implements SshBrowserTransport {
  _SshWorkspace(SshProfile target, this.client)
    : sourceId = target._mcpId,
      super._(target._server, const []) {
    playground = SshPlayground.forProfile(this, target);
  }
  final String sourceId;
  final ssh.SSHClient client;
  late final SshPlayground playground;
  final history = <String, Map<String, dynamic>>{};
  static final _script = rootBundle.loadString('assets/ssh/workspace.py');

  @override
  Future<ssh.SSHSocket> openBrowserChannel(String host, int port) =>
      client.forwardLocal(host, port);

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
    bool Function()? authorized,
  }) async {
    if (prefix == '/history') {
      if (operation['op'] == 'list') {
        return history.values.toList().reversed.toList();
      }
      final row = Map<String, dynamic>.from(operation['record'] as Map);
      history[row['rid'] as String] = row;
      if (history.length > 200) history.remove(history.keys.first);
      return {};
    }
    if (prefix.isNotEmpty) throw UnsupportedError('SSH: $prefix');
    if (authorized == null &&
        operation['op'].toString().startsWith('playground_')) {
      return playground.call(operation);
    }
    final script = await _script;
    if (authorized != null && !authorized()) {
      throw const LocalMcpError('Access revoked.');
    }
    // Only the bundled program goes into the exec command. User data travels
    // over stdin so it never becomes shell syntax or a process argument.
    final encoded = base64Encode(utf8.encode(script));
    final session = await client.execute(
      'python3 -I -c "import base64;exec(base64.b64decode(\'$encoded\'))"',
    );
    try {
      if (authorized != null && !authorized()) {
        throw const LocalMcpError('Access revoked.');
      }
      int received = 0;
      Stream<Uint8List> limited(Stream<Uint8List> stream) => stream.map((data) {
        received += data.length;
        if (received > 4 * 1024 * 1024) {
          throw const LocalMcpError('SSH result exceeds 4 MiB.');
        }
        return data;
      });
      final output = Future.wait([
        for (final stream in [session.stdout, session.stderr])
          const Utf8Decoder(allowMalformed: true)
              .bind(authorized == null ? stream : limited(stream))
              .join(),
      ], eagerError: true);
      session.write(utf8.encode('${jsonEncode(operation)}\n'));
      final streams = await (authorized == null
          ? output
          : output.timeout(const Duration(seconds: 45)));
      await session.done;
      if (session.exitCode != 0) {
        throw StateError(
          streams.last.trim().isEmpty
              ? 'SSH exit ${session.exitCode}'
              : streams.last.trim(),
        );
      }
      return jsonDecode(streams.first);
    } finally {
      session.close();
    }
  }

  @override
  void close() {
    client.close();
    super.close();
  }
}

/// A failed service probe must not look like a successful, empty listing.
class _ServiceProblem {
  const _ServiceProblem(this.code, [this.detail]);
  _ServiceProblem.failed(Object error)
    : this('load', error.toString().replaceFirst('Bad state: ', ''));
  final String code;
  final String? detail;

  Widget view(BuildContext context, ServerApi api, VoidCallback? retry) {
    final english = _english(context);
    final (title, hint) = switch (code) {
      'docker_missing' =>
        english
            ? (
                'Docker CLI not found',
                'Check that Docker is installed on this host and available to non-interactive SSH sessions.',
              )
            : ('未找到 Docker 命令', '请确认当前主机已安装 Docker，并且 SSH 非交互会话能找到 docker 命令。'),
      'docker_permission' =>
        english
            ? (
                'Docker access denied',
                'Check whether the SSH account can access the Docker socket.',
              )
            : ('没有权限访问 Docker', '请确认当前 SSH 账号有权访问 Docker 套接字。'),
      'docker_daemon' =>
        english
            ? (
                'Cannot connect to Docker',
                'Check the Docker daemon and the endpoint used by this SSH account.',
              )
            : (
                '无法连接 Docker 服务',
                '请检查 Docker 守护进程是否运行，以及当前 SSH 账号的 Docker 连接地址。',
              ),
      'docker_timeout' =>
        english
            ? (
                'Docker request timed out',
                'The Docker command did not return within 30 seconds.',
              )
            : ('读取 Docker 超时', 'Docker 命令在 30 秒内没有返回，请检查服务状态。'),
      'nginx_missing' =>
        english
            ? (
                'Nginx not detected',
                'No nginx command or configuration directory was found. Check the host and installation path.',
              )
            : ('未检测到 Nginx', '未找到 nginx 命令，也未在常用位置找到配置目录。请确认连接的主机和安装路径。'),
      'nginx_config' =>
        english
            ? (
                'Nginx configuration not found',
                'The nginx command is available. Check the configuration path on this host.',
              )
            : ('未找到 Nginx 配置目录', '已找到 nginx 命令，请确认当前主机的配置文件路径。'),
      'nginx_permission' =>
        english
            ? (
                'Nginx access denied',
                'Check whether the SSH account can read the configuration directory.',
              )
            : ('没有权限读取 Nginx 配置', '请确认当前 SSH 账号有权读取配置目录。'),
      _ =>
        english
            ? ('Could not load the list', 'Check the connection and retry.')
            : ('列表加载失败', '请检查服务器连接后重试。'),
    };
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(18),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.info_outline,
                color: colors.onSurfaceVariant,
                size: 28,
              ),
              const SizedBox(height: 8),
              Text(
                title,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (api is _SshWorkspace)
                Text(
                  api.profile.origin,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              const SizedBox(height: 6),
              Text(
                hint,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13),
              ),
              if (detail != null && detail!.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: _CopyableText(
                    detail!,
                    maxHeight: 80,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: retry,
                icon: const Icon(Icons.refresh, size: 16),
                label: Text(english ? 'Check again' : '重新检测'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
