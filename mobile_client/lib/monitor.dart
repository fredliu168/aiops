part of 'main.dart';

const sampleHost = {
  'host': 'edge-shanghai-01',
  'kernel': '6.8.0-52-generic',
  'uptime': '1855200',
  'load': ['0.42', '0.66', '0.51'],
  'memory': 8589934592,
  'available': 3221225472,
  'disk': 107374182400,
  'diskUsed': 34359738368,
};
const sampleContainers = [
  {
    'ID': 'demo-gateway',
    'Names': 'gateway',
    'Image': 'nginx:1.27',
    'State': 'running',
    'Status': 'Up 3 days',
    'Ports': '443 → 443/tcp',
  },
  {
    'ID': 'demo-postgres',
    'Names': 'postgres',
    'Image': 'postgres:16',
    'State': 'running',
    'Status': 'Up 3 days (healthy)',
  },
  {
    'ID': 'demo-backup',
    'Names': 'backup',
    'Image': 'alpine:3.21',
    'State': 'exited',
    'Status': 'Exited (0) 2 hours ago',
  },
];

class Monitor extends StatefulWidget {
  const Monitor({
    super.key,
    required this.api,
    required this.initial,
    required this.docker,
    required this.active,
  });
  final ServerApi? api;
  final Json? initial;
  final bool docker, active;
  @override
  State<Monitor> createState() => _MonitorState();
}

class _MonitorState extends State<Monitor> with WidgetsBindingObserver {
  Timer? timer;
  late final traffic = widget.docker ? null : _TrafficSampler(widget.api);
  Json? host;
  List<Json>? rows;
  String error = '', query = '';
  bool loading = false, foreground = true;
  String? pendingId;
  bool get busy => loading || pendingId != null;
  DateTime? stamp;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    host = widget.initial;
    if (host != null) stamp = DateTime.now();
    schedule();
  }

  @override
  void didUpdateWidget(Monitor old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) schedule(force: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    schedule(force: true);
  }

  void schedule({bool force = false}) {
    timer?.cancel();
    traffic?.setActive(foreground && widget.active);
    if (!foreground || !widget.active) return;
    if (force || stamp == null) refresh();
    if (widget.api != null) {
      timer = Timer.periodic(const Duration(seconds: 10), (_) => refresh());
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    traffic?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> refreshAll() async {
    await Future.wait([refresh(), if (traffic != null) traffic!.sample()]);
  }

  Future<void> refresh() async {
    if (busy) return;
    setState(() => loading = true);
    try {
      if (widget.docker) {
        rows = widget.api == null
            ? rows ?? sampleContainers
            : (await widget.api!.call({
                'op': 'docker',
                'action': 'containers',
              }) as List).cast<Json>().toList();
      } else {
        host = widget.api == null
            ? sampleHost
            : await widget.api!.call({'op': 'serverstatus'}) as Json;
      }
      stamp = DateTime.now();
      error = '';
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> changeContainer(Json row, _ContainerAction action) async {
    final id = row['ID'] as String;
    if (busy || error.isNotEmpty || id.isEmpty) return;
    final name = row['Names'] ?? id;
    setState(() => pendingId = id);
    // Pause polling through confirmation and execution. An older list request
    // must never replace the result of a mutation.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${action.label}容器？'),
        scrollable: true,
        content: Text('「$name」\n${row['Image']}\n\n${action.warning}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: action.color),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('确认${action.label}'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (confirmed != true) {
      setState(() => pendingId = null);
      return;
    }
    String message;
    try {
      final api = widget.api;
      if (api == null) {
        rows = [
          for (final item in rows!)
            if (item['ID'] != id)
              item
            else if (action != _ContainerAction.remove)
              {
                ...item,
                'State': action == _ContainerAction.start
                    ? 'running'
                    : 'exited',
                'Status': action == _ContainerAction.start
                    ? '已启动（演示）'
                    : '已停止（演示）',
              },
        ];
      } else {
        await api.call({'op': 'docker', 'action': action.name, 'id': id});
      }
      message = '已${action.label} $name';
    } on TimeoutException {
      message = '${action.label} $name 超时，请先核对实际状态';
    } catch (e) {
      message = '${action.label} $name 失败：$e';
    }
    if (!mounted) return;
    setState(() => pendingId = null);
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
    // Even a failed or timed-out call may have changed the remote state.
    await refresh();
  }

  Widget card(List<Widget> children, {Color color = Colors.white}) => Container(
    margin: const EdgeInsets.only(bottom: 14),
    padding: const EdgeInsets.all(19),
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(20),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );

  Widget metric(String title, num? used, num? total, Color color) {
    final ratio = used == null || total == null || total <= 0
        ? null
        : (used / total).clamp(0.0, 1.0);
    String gib(num n) => (n / 1073741824).toStringAsFixed(1);
    return Column(
      children: [
        Row(
          children: [
            Text(title),
            const Spacer(),
            Text(
              ratio == null ? '—' : '${(ratio * 100).round()}%',
              style: heading,
            ),
          ],
        ),
        const SizedBox(height: 8),
        LinearProgressIndicator(
          value: ratio ?? 0,
          minHeight: 9,
          color: color,
          backgroundColor: const Color(0xffedf1f6),
          borderRadius: BorderRadius.circular(8),
        ),
        if (ratio != null)
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '${gib(used!)} / ${gib(total!)} GiB',
              style: const TextStyle(color: Colors.blueGrey, height: 2),
            ),
          ),
      ],
    );
  }

  List<Widget> overview(Json h) {
    final sec = double.tryParse('${h['uptime']}')?.floor();
    final loads = h['load'] as List? ?? [];
    final mem = h['memory'] as num?, free = h['available'] as num?;
    return [
      card([
        Row(
          children: [
            Icon(
              Icons.circle,
              size: 10,
              color: error.isEmpty ? const Color(0xff50e3bd) : Colors.orange,
            ),
            const SizedBox(width: 8),
            Text(
              error.isEmpty ? '运行中' : '上次采样',
              style: const TextStyle(color: Colors.white),
            ),
          ],
        ),
        gap,
        Text(
          '${h['host']}',
          style: heading.copyWith(color: Colors.white, fontSize: 24),
        ),
        Text(
          'Linux · ${h['kernel']}',
          style: const TextStyle(color: Colors.white70),
        ),
        const Divider(height: 32, color: Colors.white24),
        Text(
          sec == null
              ? '运行时间未知'
              : '已运行  ${sec ~/ 86400} 天 ${sec ~/ 3600 % 24} 小时 ${sec ~/ 60 % 60} 分',
          style: const TextStyle(color: Colors.white),
        ),
      ], color: navy),
      if (traffic != null) card([_TrafficPanel(sampler: traffic!)]),
      card([
        const Text('资源使用', style: heading),
        gap,
        metric(
          '内存',
          mem == null || free == null ? null : mem - free,
          mem,
          blue,
        ),
        gap,
        metric('根磁盘', h['diskUsed'], h['disk'], green),
      ]),
      card([
        const Text('平均负载', style: heading),
        gap,
        Row(
          children: [
            for (int i = 0; i < 3; i++)
              Expanded(
                child: Column(
                  children: [
                    Text(
                      i < loads.length ? '${loads[i]}' : '—',
                      style: heading,
                    ),
                    Text('${[1, 5, 15][i]} 分钟'),
                  ],
                ),
              ),
          ],
        ),
      ]),
    ];
  }

  List<Widget> containers(List<Json> data) {
    final filtered = data.where(
      (r) => "${r['Names']} ${r['Image']} ${r['State']}".toLowerCase().contains(
        query,
      ),
    );
    return [
      Text(
        '共 ${data.length} 个 · ${data.where((r) => r['State'] == 'running').length} 个运行中',
        style: heading,
      ),
      const SizedBox(height: 6),
      const Text('左滑或点 ⋯ 操作，停止后可删除', style: TextStyle(color: Colors.blueGrey)),
      gap,
      TextField(
        onChanged: (s) => setState(() => query = s.trim().toLowerCase()),
        decoration: const InputDecoration(
          prefixIcon: Icon(Icons.search),
          hintText: '搜索容器、镜像或状态',
        ),
      ),
      gap,
      if (filtered.isEmpty) Text(data.isEmpty ? '暂无容器' : '没有匹配的容器'),
      for (final row in filtered)
        _ContainerTile(
          key: ValueKey((row['ID'] ?? row['Names'], row['State'])),
          row: row,
          pending: pendingId != null && pendingId == row['ID'],
          onAction: busy || error.isNotEmpty
              ? null
              : (action) => changeContainer(row, action),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) => RefreshIndicator(
    onRefresh: refreshAll,
    child: ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 18),
      children: [
        Row(
          children: [
            Expanded(
              child: Text(widget.docker ? 'Docker 容器' : '主机概览', style: heading),
            ),
            if (stamp != null)
              Text(
                '${stamp.toString().substring(11, 19)} 更新',
                style: const TextStyle(fontSize: 12, color: Colors.blueGrey),
              ),
            IconButton(
              tooltip: '刷新',
              onPressed: busy ? null : refreshAll,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        if (loading) const LinearProgressIndicator(),
        if (error.isNotEmpty)
          card([
            Text(
              '刷新失败，${stamp == null ? "请检查服务" : "以下为上次数据"}\n$error',
              style: const TextStyle(color: Colors.red),
            ),
          ]),
        if (widget.docker && rows != null) ...containers(rows!),
        if (!widget.docker && host != null) ...overview(host!),
      ],
    ),
  );
}
