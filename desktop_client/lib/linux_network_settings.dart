part of 'main.dart';

// NetworkManager owns both the temporary change and its rollback timer.
const _linuxNetworkProgram = r"""
import base64, ipaddress, json, os, re, subprocess, sys

def run(args, privileged=False):
    prefix = ["sudo", "-n"] if privileged and os.geteuid() != 0 else []
    p = subprocess.run(prefix + args, capture_output=True, text=True, timeout=12)
    if p.returncode:
        raise RuntimeError(p.stderr.strip() or p.stdout.strip() or "命令执行失败")
    return p.stdout.strip()

def nm(*args, privileged=False):
    return run(["nmcli", "--wait", "10", *args], privileged)

def checkpoint(method, signature, *args):
    return run(["busctl", "call", "org.freedesktop.NetworkManager",
                "/org/freedesktop/NetworkManager", "org.freedesktop.NetworkManager",
                method, signature, *args], True)

def field(name, dev):
    return nm("-g", name, "device", "show", dev)

def main(q):
    if not sys.platform.startswith("linux"):
        raise RuntimeError("此功能仅支持 Linux")
    action = q["action"]
    if action == "list":
        rows = []
        for line in nm("-t", "--escape", "no", "-f", "DEVICE,TYPE,STATE", "device", "status").splitlines():
            dev, kind, state = line.split(":", 2)
            if kind not in ("ethernet", "wifi", "bridge", "bond", "vlan") or not state.startswith("connected"):
                continue
            rows.append(dict(device=dev, type=kind, address=field("IP4.ADDRESS", dev).split("\n")[0],
                             gateway=field("IP4.GATEWAY", dev), dns=" , ".join(field("IP4.DNS", dev).splitlines())))
        return rows
    dev = q["device"]
    if not re.fullmatch(r"[a-zA-Z0-9_.-]{1,64}", dev):
        raise ValueError("网卡名称无效")
    if action in ("apply", "confirm"):
        address = str(ipaddress.IPv4Interface(q["address"]))
        gateway = str(ipaddress.IPv4Address(q["gateway"])) if q["gateway"] else ""
        dns = ",".join(str(ipaddress.IPv4Address(x.strip())) for x in q["dns"].split(",") if x.strip())
        props = ["ipv4.method", "manual", "ipv4.addresses", address,
                 "ipv4.gateway", gateway, "ipv4.dns", dns]
    if action == "apply":
        name = field("GENERAL.CONNECTION", dev)
        uuid = nm("-g", "connection.uuid", "connection", "show", "id", name)
        path = field("GENERAL.DBUS-PATH", dev)
        if not re.fullmatch(r"/org/freedesktop/NetworkManager/Devices/[0-9]+", path):
            raise RuntimeError("无法获取网卡的 D-Bus 路径")
        result = checkpoint("CheckpointCreate", "aouu", "1", path, "120", "0")
        match = re.search(r"/org/freedesktop/NetworkManager/Checkpoint/[0-9]+", result)
        if not match:
            raise RuntimeError("无法创建网络回滚点")
        cp = match.group()
        try:
            nm("device", "modify", dev, *props, privileged=True)
        except Exception:
            checkpoint("CheckpointRollback", "o", cp)
            raise
        return dict(checkpoint=cp, uuid=uuid)
    cp = q["checkpoint"]
    if not re.fullmatch(r"/org/freedesktop/NetworkManager/Checkpoint/[0-9]+", cp):
        raise ValueError("回滚点无效")
    if action == "rollback":
        checkpoint("CheckpointRollback", "o", cp)
        return True
    if action == "confirm":
        uuid = q["uuid"]
        if not re.fullmatch(r"[0-9a-fA-F-]{36}", uuid):
            raise ValueError("连接 UUID 无效")
        # Check the checkpoint still exists before saving the profile.
        run(["busctl", "status", "org.freedesktop.NetworkManager"])
        run(["busctl", "get-property", "org.freedesktop.NetworkManager", cp,
             "org.freedesktop.NetworkManager.Checkpoint", "Devices"])
        nm("connection", "modify", "uuid", uuid, *props, privileged=True)
        checkpoint("CheckpointDestroy", "o", cp)
        return True
    raise ValueError("未知操作")

try:
    print(json.dumps(dict(ok=True, data=main(json.loads(base64.b64decode(sys.argv[1]))))))
except Exception as e:
    print(json.dumps(dict(ok=False, error=str(e))))
""";

class _LinuxNetworkSettings extends StatefulWidget {
  const _LinuxNetworkSettings({required this.api});
  final ServerApi? api;

  @override
  State<_LinuxNetworkSettings> createState() => _LinuxNetworkSettingsState();
}

class _LinuxNetworkSettingsState extends State<_LinuxNetworkSettings> {
  final _address = TextEditingController();
  final _gateway = TextEditingController();
  final _dns = TextEditingController();
  List<Map<String, dynamic>> _devices = [];
  String? _device, _message;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    if (widget.api != null) _load();
  }

  @override
  void dispose() {
    _address.dispose();
    _gateway.dispose();
    _dns.dispose();
    super.dispose();
  }

  Future<dynamic> _request(Map<String, Object?> data, {ServerApi? api}) async {
    final encoded = base64Encode(utf8.encode(jsonEncode(data)));
    final script = base64Encode(utf8.encode(_linuxNetworkProgram));
    final result = await (api ?? widget.api!).call({
      'op': 'shell',
      'command':
          'python3 -I -c "import base64;exec(base64.b64decode(\'$script\'))" $encoded',
    }) as Map<String, dynamic>;
    if (result['code'] != 0) {
      throw StateError('${result['stderr'] ?? '命令执行失败'}');
    }
    final response =
        jsonDecode(result['stdout'] as String) as Map<String, dynamic>;
    if (response['ok'] != true) throw StateError('${response['error']}');
    return response['data'];
  }

  void _select(String device) {
    final row = _devices.firstWhere((d) => d['device'] == device);
    _device = device;
    _address.text = '${row['address'] ?? ''}';
    _gateway.text = '${row['gateway'] ?? ''}';
    _dns.text = '${row['dns'] ?? ''}';
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final rows = (await _request({'action': 'list'}) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      if (!mounted) return;
      setState(() {
        _devices = rows;
        if (rows.isEmpty) {
          _device = null;
          _message = '没有找到由 NetworkManager 管理的已连接网卡。';
        } else {
          _select(
            rows.any((r) => r['device'] == _device)
                ? _device!
                : rows.first['device'] as String,
          );
        }
      });
    } catch (e) {
      if (mounted) setState(() => _message = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _apply() async {
    final address = _address.text.trim();
    final gateway = _gateway.text.trim();
    final dns = _dns.text.trim();
    final parts = address.split('/');
    bool ipv4(String s) =>
        InternetAddress.tryParse(s)?.type == InternetAddressType.IPv4;
    if (parts.length != 2 ||
        !ipv4(parts.first) ||
        (int.tryParse(parts.last) ?? -1) < 0 ||
        (int.tryParse(parts.last) ?? 33) > 32 ||
        (gateway.isNotEmpty && !ipv4(gateway)) ||
        dns.split(',').any((s) => s.trim().isNotEmpty && !ipv4(s.trim()))) {
      setState(() => _message = '请输入有效的 IPv4/CIDR、网关和逗号分隔的 DNS。');
      return;
    }
    setState(() {
      _busy = true;
      _message = null;
    });
    final config = <String, Object?>{
      'device': _device,
      'address': address,
      'gateway': gateway,
      'dns': dns,
    };
    final current = widget.api!;
    final origin = Uri.parse(current.profile.origin);
    final previous = _devices
        .firstWhere((d) => d['device'] == _device)['address']
        .toString()
        .split('/')
        .first;
    ServerApi? moved;
    if (current is! _SshWorkspace &&
        origin.host == previous &&
        address.split('/').first != previous) {
      final p = current.profile;
      moved = ServerApi(
        ServerProfile(
          id: p.id,
          name: p.name,
          origin: origin.replace(host: address.split('/').first).toString(),
          caCertPath: p.caCertPath,
          caData: p.caData,
          allowInvalidCertificate: p.allowInvalidCertificate,
        ),
        current._secret.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
      );
    }
    try {
      final token = await _request({
        ...config,
        'action': 'apply',
      }) as Map<String, dynamic>;
      if (!mounted) return;
      final keep = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _NetworkConfirmDialog(
          onConfirm: () async {
            await _request({
              ...config,
              ...token,
              'action': 'confirm',
            }, api: moved);
          },
        ),
      );
      if (keep != true) {
        await _request({
          ...token,
          'device': config['device'],
          'action': 'rollback',
        }, api: moved);
      }
      if (mounted) {
        await _load();
        if (mounted) {
          setState(() => _message = keep == true ? '网络配置已保存。' : '已恢复原网络配置。');
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _message = '$e。若连接中断，NetworkManager 将在 120 秒后自动恢复。');
      }
    } finally {
      moved?.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: _UiLabel('Linux 网络', style: _settingsHeading),
              ),
              IconButton(
                onPressed: _busy || widget.api == null ? null : _load,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Text(
            '使用 NetworkManager 设置静态 IPv4。需要管理员权限或免密码 sudo。修改可能暂时中断连接。',
          ),
          if (widget.api == null) const Text('请先连接 Linux 服务器。'),
          if (_devices.isNotEmpty) ...[
            const SizedBox(height: 16),
            DropdownButton<String>(
              value: _device,
              isExpanded: true,
              items: [
                for (final row in _devices)
                  DropdownMenuItem(
                    value: row['device'] as String,
                    child: Text('${row['device']} · ${row['type']}'),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (value) {
                      if (value != null) setState(() => _select(value));
                    },
            ),
            for (final entry in [
              (_address, '静态 IPv4 / 前缀', '192.168.1.20/24'),
              (_gateway, '网关', '192.168.1.1'),
              (_dns, 'DNS', '1.1.1.1, 8.8.8.8'),
            ])
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: TextField(
                  controller: entry.$1,
                  enabled: !_busy,
                  decoration: InputDecoration(
                    labelText: entry.$2,
                    hintText: entry.$3,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
            const SizedBox(height: 16),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton(
                onPressed: _busy ? null : _apply,
                child: const Text('应用静态配置'),
              ),
            ),
          ],
          if (_busy) const LinearProgressIndicator(),
          if (_message != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: SelectableText(_message!),
            ),
        ],
      ),
    );
  }
}

class _NetworkConfirmDialog extends StatefulWidget {
  const _NetworkConfirmDialog({required this.onConfirm});
  final Future<void> Function() onConfirm;

  @override
  State<_NetworkConfirmDialog> createState() => _NetworkConfirmDialogState();
}

class _NetworkConfirmDialogState extends State<_NetworkConfirmDialog> {
  int _remaining = 100;
  bool _saving = false;
  String? _error;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remaining <= 1 && !_saving) {
        _timer?.cancel();
        Navigator.of(context).pop(false);
      } else {
        setState(() => _remaining = max(1, _remaining - 1));
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _confirm() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onConfirm();
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: const Text('保留网络配置？'),
      content: Text(
        '连接正常时请确认保存。未确认时，服务端将在 120 秒内自动恢复原配置。\n剩余 $_remaining 秒${_error == null ? '' : '\n$_error'}',
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('恢复原配置'),
        ),
        FilledButton(
          onPressed: _saving ? null : _confirm,
          child: const Text('确认保存'),
        ),
      ],
    ),
  );
}
