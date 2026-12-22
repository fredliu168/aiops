part of 'main.dart';

class SshDialog extends StatefulWidget {
  const SshDialog({
    super.key,
    this.initialIndex,
    this.initialHost,
    this.onSaved,
    this.connectOnOpen = false,
  });
  final int? initialIndex;
  final String? initialHost;
  final bool connectOnOpen;
  final ValueChanged<List<SshProfile>>? onSaved;
  @override
  State<SshDialog> createState() => _SshDialogState();
}

class _SshDialogState extends State<SshDialog> {
  final name = TextEditingController(),
      host = TextEditingController(),
      port = TextEditingController(text: '22'),
      user = TextEditingController(),
      password = TextEditingController();
  List<SshProfile> profiles = [];
  bool remember = true, startup = false;
  bool missingPassword = false;
  final errorLabel = GlobalKey();
  bool get active => mounted && ModalRoute.of(context)?.isCurrent == true;
  late bool automatic = widget.connectOnOpen;
  SshProfile? get current => selected < 0 ? null : profiles[selected];
  int get portNumber => int.tryParse(port.text.trim(), radix: 10) ?? 0;
  bool get canReuse =>
      remember &&
      !missingPassword &&
      current?.hasPassword == true &&
      current!.matches(host.text.trim(), portNumber, user.text.trim());
  int selected = -1;
  bool busy = true;
  String? error;
  String tr(String zh, String en) => _english(context) ? en : zh;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      profiles = SshProfile._load(prefs);
      final index = widget.initialHost != null ? -1 : widget.initialIndex ?? 0;
      select(index < profiles.length ? index : -1);
      if (widget.initialHost != null) host.text = widget.initialHost!;
      if (automatic && canReuse) {
        final secret = await savedPassword();
        if (active && secret != null) {
          await login(current!, secret, prefs);
        }
      }
    } catch (e) {
      showError(e);
    } finally {
      if (active) {
        setState(() {
          busy = false;
          automatic = false;
        });
      }
    }
  }

  Future<String?> savedPassword() async {
    try {
      final secret = await current!._readPassword();
      if (secret != null && secret.isNotEmpty) return secret;
      if (mounted) {
        missingPassword = true;
        showError(
          tr('找不到已保存的密码，请重新输入。', 'Saved password not found. Enter it again.'),
        );
      }
    } catch (_) {
      if (mounted) {
        showError(
          tr(
            '无法读取本机安全存储，请解锁后重试或重新输入密码。',
            'Cannot read secure storage. Unlock it and retry or enter your password.',
          ),
        );
      }
    }
    return null;
  }

  void showError(Object e) {
    if (!mounted) return;
    setState(
      () => error = e is ssh.SSHAuthFailError
          ? tr(
              'SSH 认证失败，请检查用户名和密码。',
              'SSH authentication failed. Check your username and password.',
            )
          : e.toString().replaceFirst('Bad state: ', ''),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final label = errorLabel.currentContext;
      if (label != null) Scrollable.ensureVisible(label);
    });
  }

  void select(int index) {
    setState(() {
      selected = index;
      final p = current;
      name.text = p?.name ?? '';
      host.text = p?.host ?? '';
      port.text = p?.port.toString() ?? '22';
      user.text = p?.user ?? '';
      remember = p?.rememberPassword ?? true;
      startup = p?.connectOnStartup ?? false;
      missingPassword = false;
      password.clear();
      error = null;
    });
  }

  @override
  void dispose() {
    pending?.close();
    for (final c in [name, host, port, user, password]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> save({bool connect = false, bool remove = false}) async {
    final h = host.text.trim(), u = user.text.trim(), n = portNumber;
    if (!remove) {
      if (h.isEmpty ||
          RegExp(r'[\s/@?#]').hasMatch(h) ||
          (h.contains(':') && InternetAddress.tryParse(h) == null) ||
          u.isEmpty ||
          n < 1 ||
          n > 65535) {
        showError(
          tr(
            '请填写主机名或 IP、用户名和有效端口（1–65535）',
            'Enter a host or IP, username and port (1–65535).',
          ),
        );
        return;
      }
      if ((connect || startup) && password.text.isEmpty && !canReuse) {
        showError(tr('请输入密码', 'Enter a password.'));
        return;
      }
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final next = [...profiles];
      final previous = current;
      SshProfile? updated;
      var secret = password.text;
      var index = selected;
      if (remove) {
        final yes = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('删除已保存的 SSH 连接？', 'Delete saved SSH profile?')),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const _UiLabel('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const _UiLabel('删除'),
              ),
            ],
          ),
        );
        if (yes != true || !mounted) return;
        next.removeAt(index);
        index = -1;
      } else {
        final reuse = secret.isEmpty && canReuse;
        if (connect && reuse) {
          final saved = await savedPassword();
          if (!mounted || saved == null) return;
          secret = saved;
        }
        if (startup) {
          for (var i = 0; i < next.length; i++) {
            if (next[i].connectOnStartup) next[i] = next[i]._withoutStartup();
          }
        }
        updated = SshProfile(
          name: name.text.trim(),
          host: h,
          port: n,
          user: u,
          rememberPassword: remember,
          connectOnStartup: startup,
          profileId:
              previous != null &&
                  previous.matches(h, n, u) &&
                  (reuse || !previous.hasPassword)
              ? previous._profileId
              : SshProfile._newId(),
          credentialId: reuse
              ? previous!._credentialId
              : remember && secret.isNotEmpty
              ? SshProfile._newId()
              : null,
        );
        if (index < 0) {
          index = next.length;
          next.add(updated);
        } else {
          next[index] = updated;
        }
      }
      final onSaved = widget.onSaved;
      final prefs = await SharedPreferences.getInstance();
      try {
        await SshProfile._persist(
          prefs,
          next,
          previous: previous,
          updated: updated,
          password: secret,
        );
      } catch (_) {
        if (mounted) {
          showError(
            tr(
              '无法保存 SSH 配置或更新本机安全存储，请检查权限后重试。',
              'Could not save the SSH profile or update secure storage. Check permissions and retry.',
            ),
          );
        }
        return;
      }
      onSaved?.call(next);
      if (!mounted) return;
      profiles = next;
      select(index);
      if (connect && active) {
        await login(updated!, secret, prefs);
      }
    } catch (e) {
      showError(e);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  ssh.SSHClient? pending;

  Future<void> login(
    SshProfile target,
    String secret,
    SharedPreferences prefs,
  ) async {
    final h = target.host, n = target.port, u = target.user;
    final endpoint = '$h:$n';
    String? failure;
    Future<bool> verify(String type, Uint8List bytes) async {
      if (!active) return false;
      final fingerprint = utf8.decode(bytes);
      final key = 'ssh.hostkey.$endpoint';
      final known = prefs.getString(key);
      if (known != null) {
        if (known == fingerprint) return true;
        failure = tr(
          '主机指纹已变化，已阻止连接。请联系管理员核实。',
          'Host fingerprint changed. Connection blocked. Contact your administrator.',
        );
        return false;
      }
      final trust = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            tr('请与管理员核对主机指纹', 'Verify the fingerprint with your administrator'),
          ),
          content: SelectableText('$endpoint\n$type\n$fingerprint'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const _UiLabel('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('信任并连接', 'Trust and connect')),
            ),
          ],
        ),
      );
      return trust == true &&
          mounted &&
          await prefs.setString(key, fingerprint);
    }

    final socket = await ssh.SSHSocket.connect(
      h,
      n,
      timeout: const Duration(seconds: 10),
    );
    if (!active) {
      socket.destroy();
      return;
    }
    try {
      var passwordOnce = secret;
      final client = pending = ssh.SSHClient(
        socket,
        username: u,
        handshakeTimeout: const Duration(seconds: 90),
        authTimeout: const Duration(seconds: 20),
        onPasswordRequest: () {
          final value = passwordOnce;
          passwordOnce = '';
          return active ? value : null;
        },
        onVerifyHostKey: verify,
      );
      setState(() {});
      await client.authenticated;
      passwordOnce = '';
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
        client.close();
        return;
      }
      pending = null;
      Navigator.pop(context, _SshWorkspace(target, client));
    } catch (e) {
      pending?.close();
      pending = null;
      socket.destroy();
      if (failure != null) throw StateError(failure!);
      rethrow;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (automatic) {
      return AlertDialog(
        title: Text(tr('正在连接 SSH…', 'Connecting to SSH…')),
        content: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (current != null) Text(current!.label),
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const _UiLabel('取消'),
          ),
        ],
      );
    }

    Widget field(TextEditingController controller, String title) => TextField(
      controller: controller,
      enabled: !busy,
      obscureText: controller == password,
      autocorrect: false,
      enableSuggestions: controller != password,
      onChanged: controller == host || controller == port || controller == user
          ? (_) => setState(() {})
          : null,
      decoration: InputDecoration(labelText: title),
    );
    return AlertDialog(
      title: Text(tr('SSH 连接', 'SSH connections')),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButton<int>(
                isExpanded: true,
                value: selected,
                onChanged: busy ? null : (v) => select(v!),
                items: [
                  DropdownMenuItem(
                    value: -1,
                    child: Text(tr('+ 添加 SSH 连接', '+ Add SSH connection')),
                  ),
                  for (var i = 0; i < profiles.length; i++)
                    DropdownMenuItem(
                      value: i,
                      child: Text(
                        profiles[i].label,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
              field(name, tr('名称（可选）', 'Name (optional)')),
              Row(
                children: [
                  Expanded(child: field(host, tr('主机名或 IP', 'Hostname or IP'))),
                  const SizedBox(width: 16),
                  SizedBox(width: 90, child: field(port, tr('端口', 'Port'))),
                ],
              ),
              field(user, tr('用户名', 'Username')),
              field(
                password,
                canReuse
                    ? tr(
                        '密码（留空沿用已保存的密码）',
                        'Password (leave blank to keep saved password)',
                      )
                    : tr('密码', 'Password'),
              ),
              CheckboxListTile(
                value: remember,
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  tr('在本机安全存储中保存密码', 'Save password in secure storage'),
                ),
                onChanged: busy
                    ? null
                    : (value) => setState(() {
                        remember = value!;
                        if (!remember) startup = false;
                      }),
              ),
              if (remember)
                CheckboxListTile(
                  value: startup,
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(tr('启动客户端时自动连接', 'Connect on startup')),
                  onChanged: busy
                      ? null
                      : (value) => setState(() => startup = value!),
                ),
              if (current?.hasPassword == true && !missingPassword && !canReuse)
                Text(
                  tr('保存后将移除原密码。', 'Saving will remove the previous password.'),
                ),

              if (pending != null) const LinearProgressIndicator(),
              if (error != null)
                Text(
                  error!,
                  key: errorLabel,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (selected >= 0)
          TextButton(
            onPressed: busy ? null : () => save(remove: true),
            child: const _UiLabel('删除'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const _UiLabel('关闭'),
        ),
        TextButton(
          onPressed: busy ? null : () => save(),
          child: const _UiLabel('保存'),
        ),
        FilledButton(
          onPressed: busy ? null : () => save(connect: true),
          child: Text(tr('保存并连接', 'Save and connect')),
        ),
      ],
    );
  }
}
