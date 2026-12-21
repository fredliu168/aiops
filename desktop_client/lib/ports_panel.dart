part of 'main.dart';

class PortsPanel extends StatefulWidget {
  const PortsPanel({super.key, required this.api});
  final ServerApi api;
  @override
  State<PortsPanel> createState() => _PortsPanelState();
}

// A UFW rule applies to the protocol and port across all local addresses.
class _ListeningPort {
  _ListeningPort(this.protocol, this.number);

  final String protocol;
  final int number;
  final addresses = <String>{};
  final processes = <String>{};

  static List<_ListeningPort> parse(String output) {
    final rows = <(String, int), _ListeningPort>{};
    final endpoint = RegExp(r'^(.+):([0-9]{1,5})$');
    final process = RegExp(r'"([^"]+)"');
    for (final line in output.split('\n')) {
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length < 6) continue;
      final protocol = switch (fields.first) {
        'tcp' || 'tcp6' => 'tcp',
        'udp' || 'udp6' => 'udp',
        _ => null,
      };
      final match = endpoint.firstMatch(fields[4]);
      if (protocol == null || match == null) continue;
      final number = int.parse(match[2]!);
      if (number < 1 || number > 65535) continue;
      final key = (protocol, number);
      final row = rows.putIfAbsent(key, () => _ListeningPort(protocol, number));
      row.addresses.add(match[1]!);
      row.processes.addAll(process.allMatches(line).map((m) => m[1]!));
    }
    return rows.values.toList();
  }
}

class _PortsPanelState extends State<PortsPanel> {
  final ports = TextEditingController(), source = TextEditingController();
  final ssh = TextEditingController(text: '22');
  String protocol = 'tcp', rules = '', message = '';
  List<_ListeningPort> listeners = [];
  final directRules = <(String, int), Set<String>>{};
  bool busy = false, active = false;
  String sshInfo = '';
  final units = <String, Map<String, String>>{};
  static const sshUnits = [
    'ssh.socket',
    'sshd.socket',
    'ssh.service',
    'sshd.service',
  ];
  String readable(Object e) => e is StateError ? e.message : e.toString();

  @override
  void initState() {
    super.initState();
    run(refresh);
  }

  @override
  void dispose() {
    ports.dispose();
    source.dispose();
    ssh.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() work) async {
    if (busy) return;
    setState(() {
      busy = true;
      message = '';
    });
    try {
      await work();
    } catch (e) {
      if (mounted) setState(() => message = readable(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String> host(String command) async {
    // All variable arguments below are validated and canonicalized before use.
    final script =
        '''
if [ -x /host-bin/host-run ]; then
  /host-bin/host-run /usr/bin/env LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin $command
elif [ -e /.dockerenv ] || [ -e /run/.containerenv ]; then
  echo '容器缺少宿主机执行接口 /host-bin/host-run' >&2; exit 1
else
  LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin $command
fi''';
    final result = await widget.api.call({'op': 'shell', 'command': script});
    if (result['code'] != 0) {
      throw StateError(
        [result['stderr'], result['stdout']]
            .whereType<String>()
            .where((v) => v.trim().isNotEmpty)
            .join('\n')
            .trim(),
      );
    }
    return (result['stdout'] as String).trim();
  }

  Future<void> refresh() async {
    if (!mounted) return;
    setState(() {
      active = false;
      units.clear();
      sshInfo = '';
      rules = '';
      listeners = [];
      directRules.clear();
    });
    final errors = <String>[];
    try {
      final output = await host('ss -lntup');
      if (mounted) setState(() => listeners = _ListeningPort.parse(output));
    } catch (e) {
      errors.add('监听端口读取失败：$e');
    }
    try {
      final output = await host('ufw status numbered');
      if (mounted) {
        setState(() {
          rules = output;
          active = output.split('\n').first.trim() == 'Status: active';
          // Only label explicit, unrestricted rules. A listener is not proof
          // that a port is reachable, and a range or CIDR may only cover part.
          final rule = RegExp(
            r'^\s*\[\s*\d+\]\s+(\d+)/(tcp|udp)(?:\s+\(v6\))?\s+'
            r'(ALLOW|DENY|REJECT)\s+IN\s+Anywhere(?:\s+\(v6\))?\s*(?:#.*)?$',
          );
          for (final line in output.split('\n')) {
            final match = rule.firstMatch(line);
            if (match == null) continue;
            final key = (match[2]!, int.parse(match[1]!));
            directRules.putIfAbsent(key, () => {}).add(match[3]!);
          }
        });
      }
    } catch (e) {
      final reason = readable(e);
      rules = reason.contains('not found') || reason.contains('No such file')
          ? '宿主机未找到 UFW，入站规则暂不可用。'
          : '无法读取规则：$reason';
    }
    if (mounted) {
      try {
        final result = await host(
          "sh -c 'systemctl show -p Version >/dev/null || exit 1; for unit in ssh.socket sshd.socket ssh.service sshd.service; do systemctl show \"\$unit\" -p Id -p LoadState -p ActiveState -p UnitFileState; echo; done'",
        );
        for (final block in result.split(RegExp(r'\n\s*\n'))) {
          final info = <String, String>{};
          for (final line in block.split('\n')) {
            final i = line.indexOf('=');
            if (i > 0) info[line.substring(0, i)] = line.substring(i + 1);
          }
          final id = info['Id'];
          if (id != null &&
              sshUnits.contains(id) &&
              info['LoadState'] == 'loaded') {
            units[id] = info;
          }
        }
        sshInfo = units.isEmpty
            ? '未检测到可控制的 OpenSSH 服务'
            : units.entries
                  .map((e) => '${e.key} · ${e.value['ActiveState']}')
                  .join('   ');
      } catch (e) {
        sshInfo = '无法读取 SSH 服务：${readable(e)}';
      }
    }
    if (errors.isNotEmpty) throw StateError(errors.join('\n'));
  }

  int port(String value) {
    final n = int.tryParse(value);
    if (n == null || n < 1 || n > 65535) {
      throw const FormatException('端口应为 1–65535');
    }
    return n;
  }

  String portRange(String value) {
    final match = RegExp(r'^(\d{1,5})(?:[-:](\d{1,5}))?$')
        .firstMatch(value.trim());
    if (match == null) throw const FormatException('请输入单个端口或范围，如 8080-8090');
    final first = port(match[1]!);
    if (match[2] == null) return '$first';
    final last = port(match[2]!);
    if (first > last) throw const FormatException('起始端口大于结束端口');
    return '$first:$last';
  }

  String address(String input) {
    final value = input.trim();
    if (value.isEmpty || value == 'any') return 'any';
    final parts = value.split('/');
    final ip = InternetAddress.tryParse(parts.first);
    if (ip == null ||
        parts.length > 2 ||
        !RegExp(r'^[a-fA-F0-9:.]+$').hasMatch(parts.first)) {
      throw const FormatException('来源应为 IP 地址或 CIDR 网段');
    }
    if (parts.length == 1) return ip.address;
    final bits = int.tryParse(parts.last);
    if (bits == null ||
        bits < 0 ||
        bits > (ip.type == InternetAddressType.IPv4 ? 32 : 128)) {
      throw const FormatException('来源网段前缀长度无效');
    }
    return '${ip.address}/$bits';
  }

  Future<void> change(
    bool allow, {
    bool sshRule = false,
    _ListeningPort? listener,
  }) async {
    if (!active) return;
    final api = widget.api;
    final target =
        listener?.number.toString() ??
        (sshRule ? port(ssh.text.trim()).toString() : portRange(ports.text));
    final from = sshRule || listener != null ? 'any' : address(source.text);
    final proto = listener?.protocol ?? (sshRule ? 'tcp' : protocol);
    final isSsh =
        sshRule ||
        (proto == 'tcp' &&
            (target == '22' ||
                target == ssh.text.trim() ||
                (listener?.processes.contains('sshd') ?? false)));
    final en = _english(context);
    final endpoint = '${proto.toUpperCase()} $target';
    final title = listener == null && !sshRule
        ? (en ? 'Apply inbound rule?' : '应用入站规则？')
        : en
        ? "${allow ? 'Open' : 'Close'} ${isSsh ? 'SSH ' : ''}port $target?"
        : "${allow ? '开启' : '关闭'}${isSsh ? ' SSH ' : ''}端口 $target？";
    final description = en
        ? "${allow ? 'Allow' : 'Block'} incoming $endpoint traffic from ${from == 'any' ? 'any source' : from} on all local addresses."
        : "${allow ? '允许' : '拒绝'}来自${from == 'any' ? '任意地址' : from} 的 $endpoint 入站连接，适用于所有本地地址。";
    final confirmed = await showMacDialog<bool>(
      context: context,
      builder: (ctx) => MacDialog(
        title: Text(title),
        content: Text(
          [
            description,
            en
                ? 'UFW will prepend a new rule or update a matching rule in place.'
                : '新规则将置于 UFW 入站规则首位，已有同条件规则将原位更新。',
            if (!allow && isSsh)
              en
                  ? 'This may block new SSH connections. Check that you have another way in.'
                  : '关闭后可能阻止新的 SSH 连接，请先确认有其他登录方式。',
            if (!allow && !isSsh && listener != null)
              en
                  ? 'If this is your management port, you may lose access.'
                  : '如果这是当前管理端口，关闭后可能无法重新连接。',
          ].join('\n'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const _UiLabel('应用'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || widget.api != api) return;
    final rule =
        "${allow ? 'allow' : 'deny'} in proto $proto from $from to any port $target";
    var output = await host('ufw prepend $rule');
    // UFW can skip a prepend even for the opposite action. An unpositioned
    // rule updates the same match in place without deleting it first.
    if (!mounted || widget.api != api) return;
    if (output.contains('Skipping inserting existing rule')) {
      output = await host('ufw $rule');
    }
    if (!mounted || widget.api != api) return;
    await refresh();
    if (!mounted) return;
    if (listener != null) {
      final expected = allow ? 'ALLOW' : 'DENY';
      final actions = directRules[(proto, listener.number)];
      if (!active ||
          actions == null ||
          actions.length != 1 ||
          !actions.contains(expected)) {
        throw StateError(
          en
              ? 'Could not confirm the $endpoint rule. Check UFW inbound rules.\n$output'
              : '未能确认 $endpoint 的规则，请检查 UFW 入站规则。\n$output',
        );
      }
      output = en
          ? "UFW · $endpoint · ${allow ? 'Allow' : 'Deny'}"
          : "UFW · $endpoint · ${allow ? '已放行' : '已阻止'}";
    }
    setState(() => message = output);
  }

  String get serviceState {
    final states = units.values.map((u) => u['ActiveState']).toSet();
    if (states.contains('deactivating')) return '正在停止';
    if (states.contains('activating')) return '正在启动';
    if (states.contains('active') || states.contains('reloading')) return '运行中';
    if (states.contains('failed')) return '故障';
    if (states.length == 1 && states.contains('inactive')) return '已停止';
    return '未知';
  }

  String get sshRules {
    final port = int.tryParse(ssh.text.trim());
    if (port == null || port < 1 || port > 65535) return '请输入有效端口';
    final pattern = RegExp(r'^\s*\[\s*\d+\]\s+(\d+)(?::(\d+))?(?:/tcp)?(?=\s)');
    final matches = rules.split('\n').where((line) {
      final match = pattern.firstMatch(line);
      if (match == null) return false;
      final first = int.parse(match[1]!);
      return port >= first && port <= int.parse(match[2] ?? match[1]!);
    });
    return matches.isEmpty ? '没有匹配的显式 TCP 端口规则' : matches.join('\n');
  }

  Future<void> changeService(bool start) async {
    final sockets = units.keys.where((u) => u.endsWith('.socket'));
    final services = units.keys.where((u) => u.endsWith('.service'));
    final preferred = sockets.where(
      (u) =>
          units[u]!['UnitFileState'] == 'enabled' ||
          units[u]!['ActiveState'] == 'active',
    );
    final target = start
        ? [preferred.firstOrNull ?? services.firstOrNull ?? sockets.first]
        : [...sockets, ...services];
    final action = start ? '启动' : '停止';
    final confirmed = await _confirmNginx(
      context,
      '$action SSH 服务？',
      '通过 systemd $action ${target.join('、')}。${start ? '服务将按已有 SSH 配置监听。' : '所有 SSH 监听端口都将停止接受新连接，现有会话也可能中断。'}',
      action,
    );
    if (!confirmed || !mounted) return;
    try {
      await host('systemctl ${start ? 'start' : 'stop'} ${target.join(' ')}');
    } finally {
      await refresh();
    }
    if (mounted && serviceState != (start ? '运行中' : '已停止')) {
      setState(() => message = '$action命令已返回，服务器报告的 SSH 状态为「$serviceState」。');
    }
  }

  Widget listenerTable() {
    final en = _english(context);
    if (listeners.isEmpty) {
      return Text(en ? 'No listening ports' : '暂无监听端口');
    }
    final colors = Theme.of(context).colorScheme;
    final enabled = active && !busy;
    Widget action(_ListeningPort listener, bool allow) {
      final label = allow ? (en ? 'Open' : '开启') : _ui(context, '关闭');
      return Expanded(
        child: TextButton(
          key: ValueKey(
            'port-${allow ? 'open' : 'close'}-${listener.protocol}-${listener.number}',
          ),
          style: TextButton.styleFrom(
            foregroundColor: allow ? colors.primary : colors.error,
            minimumSize: const Size(44, 28),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            textStyle: Theme.of(context).textTheme.labelMedium?.copyWith(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              letterSpacing: 0,
            ),
          ),
          onPressed: enabled
              ? () => run(() => change(allow, listener: listener))
              : null,
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      );
    }

    String ruleLabel(_ListeningPort listener) {
      final actions = directRules[(listener.protocol, listener.number)];
      if (actions == null) return '—';
      if (actions.length > 1) return en ? 'Mixed' : '混合';
      return actions.single == 'ALLOW'
          ? (en ? 'Allow' : '放行')
          : (en ? 'Block' : '阻止');
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 520;
        Widget cell(String value, {int flex = 1}) => Expanded(
          flex: flex,
          child: Tooltip(
            message: value,
            child: Text(value, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        );
        Widget row(_ListeningPort? listener) {
          final header = listener == null;
          final protocol =
              listener?.protocol.toUpperCase() ?? _ui(context, '协议');
          final number = listener?.number.toString() ?? _ui(context, '端口');
          final addresses =
              listener?.addresses.join(', ') ?? _ui(context, '本地地址');
          final processes = header
              ? _ui(context, '进程')
              : listener.processes.isEmpty
              ? '—'
              : listener.processes.join(', ');
          return Container(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
            decoration: BoxDecoration(
              color: header ? colors.onSurface.withValues(alpha: .055) : null,
              border: Border(
                bottom: BorderSide(color: Theme.of(context).dividerColor),
              ),
            ),
            child: DefaultTextStyle.merge(
              style: TextStyle(
                fontSize: 12,
                fontWeight: header ? FontWeight.w600 : FontWeight.normal,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (compact)
                        cell('$protocol $number', flex: 2)
                      else ...[
                        cell(protocol),
                        cell(number),
                        cell(addresses, flex: 2),
                        cell(processes, flex: 2),
                      ],
                      cell(header ? 'UFW' : ruleLabel(listener)),
                      SizedBox(
                        width: en ? 108 : 94,
                        child: header
                            ? Center(child: Text(_ui(context, '操作')))
                            : Row(
                                children: [
                                  action(listener, true),
                                  action(listener, false),
                                ],
                              ),
                      ),
                    ],
                  ),
                  if (compact && !header)
                    Tooltip(
                      message: '$addresses · $processes',
                      child: Text(
                        '$addresses · $processes',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: colors.onSurfaceVariant),
                      ),
                    ),
                ],
              ),
            ),
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              active
                  ? (en
                        ? 'UFW shows exact rules for any source. These controls change inbound rules only.'
                        : 'UFW 列仅显示不限来源的单端口规则。开启或关闭只影响入站规则，不会启停进程。')
                  : (en
                        ? 'Port controls require an active UFW firewall.'
                        : 'UFW 未启用或不可用，暂时无法开关端口。'),
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            row(null),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 250),
              child: ListView.builder(
                primary: false,
                shrinkWrap: true,
                itemCount: listeners.length,
                itemBuilder: (_, i) => row(listeners[i]),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = active && !busy;
    Widget field(
      TextEditingController controller,
      String label,
      double width,
    ) => SizedBox(
      width: width,
      child: TextField(
        controller: controller,
        onChanged: controller == ssh ? (_) => setState(() {}) : null,
        enabled: !busy,
        decoration: InputDecoration(
          labelText: _ui(context, label),
          border: const OutlineInputBorder(),
          isDense: true,
        ),
      ),
    );
    Widget section(String title, Widget child) => Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _ui(context, title),
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
    return ListView(
      children: [
        Row(
          children: [
            const Expanded(child: _UiLabel('SSH 与端口', style: _settingsHeading)),
            TextButton.icon(
              icon: const Icon(Icons.desktop_windows),
              label: Text(_english(context) ? "Remote desktop" : "远程桌面"),
              onPressed: () {
                final windows = context
                    .findAncestorStateOfType<_DesktopWindowsState>();
                if (windows != null) {
                  windows.openRemoteDesktop();
                  return;
                }
                showMacDialog<void>(
                  context: context,
                  builder: (_) =>
                      _DesktopDialog(widget.api.portMappings.desktop),
                );
              },
            ),
            TextButton.icon(
              icon: const Icon(Icons.swap_horiz),
              label: Text(_english(context) ? 'Port mapping' : '端口映射'),
              onPressed: () => showMacDialog<void>(
                context: context,
                builder: (_) => _MappingDialog(widget.api.portMappings),
              ),
            ),
            IconButton(
              tooltip: _ui(context, '刷新端口与规则'),
              onPressed: busy ? null : () => run(refresh),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        if (busy) const LinearProgressIndicator(),
        if (message.isNotEmpty) _CopyableText(message, maxHeight: 100),
        section(
          'SSH 访问',
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '${_ui(context, "服务状态")} · ${_ui(context, serviceState)}',
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  FilledButton(
                    onPressed:
                        !busy && units.isNotEmpty && serviceState != '运行中'
                        ? () => run(() => changeService(true))
                        : null,
                    child: const _UiLabel('启动 SSH 服务'),
                  ),
                  OutlinedButton(
                    onPressed:
                        !busy && units.isNotEmpty && serviceState != '已停止'
                        ? () => run(() => changeService(false))
                        : null,
                    child: const _UiLabel('停止 SSH 服务'),
                  ),
                ],
              ),
              if (sshInfo.isNotEmpty) Text(sshInfo),
              if (active) ...[
                const Divider(),
                Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    field(ssh, 'SSH 监听端口', 150),
                    OutlinedButton(
                      onPressed: enabled
                          ? () => run(() => change(true, sshRule: true))
                          : null,
                      child: const _UiLabel('放行端口'),
                    ),
                    OutlinedButton(
                      onPressed: enabled
                          ? () => run(() => change(false, sshRule: true))
                          : null,
                      child: const _UiLabel('阻止端口'),
                    ),
                  ],
                ),
                Text('${_ui(context, "UFW 端口规则")} · ${_ui(context, sshRules)}'),
              ],
            ],
          ),
        ),
        section('监听端口', listenerTable()),
        section(
          'UFW 入站规则',
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _CopyableText(
                rules.isEmpty ? '暂未取得防火墙状态' : rules,
                maxHeight: 220,
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  field(ports, '端口或范围', 160),
                  field(source, '来源 IP / CIDR，留空为任意', 240),
                  DropdownButton<String>(
                    value: protocol,
                    items: const [
                      DropdownMenuItem(value: 'tcp', child: Text('TCP')),
                      DropdownMenuItem(value: 'udp', child: Text('UDP')),
                    ],
                    onChanged: busy
                        ? null
                        : (v) => setState(() => protocol = v!),
                  ),
                  FilledButton(
                    onPressed: enabled ? () => run(() => change(true)) : null,
                    child: const _UiLabel('允许'),
                  ),
                  OutlinedButton(
                    onPressed: enabled ? () => run(() => change(false)) : null,
                    child: const _UiLabel('拒绝'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
