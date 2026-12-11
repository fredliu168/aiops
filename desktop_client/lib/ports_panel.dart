part of 'main.dart';

class PortsPanel extends StatefulWidget {
  const PortsPanel({super.key, required this.api});
  final ServerApi api;
  @override
  State<PortsPanel> createState() => _PortsPanelState();
}

class _PortsPanelState extends State<PortsPanel> {
  final ports = TextEditingController(), source = TextEditingController();
  final ssh = TextEditingController(text: '22');
  String protocol = 'tcp', rules = '', listeners = '', message = '';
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

  bool hostManaged = false;

  Future<void> refresh() async {
    if (!mounted) return;
    setState(() {
      active = false;
      units.clear();
      sshInfo = '';
      rules = '';
      listeners = '';
    });
    final errors = <String>[];
    try {
      final status = await widget.api.call({
        'op': 'hostread',
        'operation': {'action': 'status'},
      });
      if (!mounted) return;
      hostManaged = true;
      final hostUnits = status['ssh'] as Map;
      setState(() {
        listeners = status['listeners'] as String;
        for (final unit in sshUnits) {
          final info = Map<String, String>.from(hostUnits[unit] as Map);
          if (info['LoadState'] == 'loaded') units[unit] = info;
        }
        sshInfo = units.entries
            .map((entry) => '${entry.key} · ${entry.value["ActiveState"]}')
            .join('   ');
        rules = '宿主机防火墙规则尚未接入';
      });
      return;
    } catch (_) {
      // Preserve direct-host deployments until an agent is installed.
    }
    try {
      final output = await host('ss -lntup');
      if (mounted) setState(() => listeners = output);
    } catch (e) {
      errors.add('监听端口读取失败：$e');
    }
    try {
      final output = await host('ufw status numbered');
      if (mounted) {
        setState(() {
          rules = output;
          active = output.split('\n').first.trim() == 'Status: active';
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

  Future<void> change(bool allow, {bool sshRule = false}) async {
    final target = sshRule
        ? port(ssh.text.trim()).toString()
        : portRange(ports.text);
    final from = sshRule ? 'any' : address(source.text);
    final proto = sshRule ? 'tcp' : protocol;
    final action = allow ? '允许' : '拒绝';
    final description =
        '$action来自 ${from == 'any' ? '任意地址' : from} 的 ${proto.toUpperCase()} $target 入站连接。';
    final confirmed = await showMacDialog<bool>(
      context: context,
      builder: (ctx) => MacDialog(
        title: Text(sshRule ? '${allow ? '开放' : '关闭'} SSH 端口？' : '应用入站规则？'),
        content: Text(
          '$description\n规则将置于 UFW 入站规则首位。${sshRule && !allow ? '\n关闭后将阻止新的 SSH 连接。' : ''}',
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
    if (confirmed != true || !mounted) return;
    final output = await host(
      'ufw prepend ${allow ? 'allow' : 'deny'} in proto $proto from $from to any port $target',
    );
    await refresh();
    if (mounted) setState(() => message = output);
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
      if (!hostManaged) {
        await host('systemctl ${start ? "start" : "stop"} ${target.join(" ")}');
      } else
        for (final unit in target) {
          final operation = <String, Object?>{
            'action': start ? 'ssh_start' : 'ssh_stop',
            'unit': unit,
          };
          final approval = await confirmAdministratorOperation(
            context,
            widget.api,
            operation,
          );
          if (approval == null) return;
          await widget.api.executeAdministratorOperation(
            operation,
            approval['approval'] as String,
          );
        }
    } finally {
      await refresh();
    }
    if (mounted && serviceState != (start ? '运行中' : '已停止')) {
      setState(() => message = '$action命令已返回，服务器报告的 SSH 状态为「$serviceState」。');
    }
  }

  Widget listenerTable() {
    final rows = <List<String>>[];
    for (final line in listeners.split('\n')) {
      final fields = line.trim().split(RegExp(r'\s+'));
      if (fields.length < 6 ||
          !['tcp', 'udp', 'tcp6', 'udp6'].contains(fields.first)) {
        continue;
      }
      final endpoint = fields[4], split = endpoint.lastIndexOf(':');
      final processes = RegExp(r'"([^"]+)"')
          .allMatches(line)
          .map((m) => m[1]!)
          .toSet();
      rows.add([
        fields.first.toUpperCase(),
        split < 0 ? '—' : endpoint.substring(split + 1),
        split < 0 ? endpoint : endpoint.substring(0, split),
        processes.isEmpty ? '—' : processes.join('、'),
      ]);
    }
    if (rows.isEmpty) return Text(listeners.isEmpty ? '暂未取得监听信息' : '无监听端口');
    Widget row(List<String> cells, {bool header = false}) => Container(
      padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 10),
      decoration: BoxDecoration(
        color: header ? paleBlue : null,
        border: const Border(bottom: BorderSide(color: Color(0xffe5eaf3))),
      ),
      child: Row(
        children: [
          for (var i = 0; i < cells.length; i++)
            Expanded(
              flex: i < 2 ? 1 : 3,
              child: Tooltip(
                message: cells[i],
                child: Text(
                  cells[i],
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: header ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
    return Column(
      children: [
        row(['协议', '端口', '本地地址', '进程'], header: true),
        SizedBox(
          height: min(250.0, rows.length * 36.0),
          child: ListView.builder(
            primary: false,
            itemCount: rows.length,
            itemBuilder: (_, i) => row(rows[i]),
          ),
        ),
      ],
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
            const Expanded(
              child: _UiLabel(
                '系统配置',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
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
