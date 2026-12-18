part of 'main.dart';

/// 概览页「系统负载」卡片：三条负载进度条 + 负载趋势图。
class _LoadPanel extends StatefulWidget {
  const _LoadPanel({super.key, required this.api, this.initial = const []});

  final ServerApi api;

  /// 连接时 `serverstatus` 返回的负载，作为趋势图的初值。
  final List<dynamic> initial;

  @override
  State<_LoadPanel> createState() => _LoadPanelState();
}

class _LoadPanelState extends State<_LoadPanel> {
  static const _interval = Duration(seconds: 5);
  static const _historyLength = 40;

  final _one = <double>[];
  final _five = <double>[];
  final _fifteen = <double>[];
  Timer? _timer;
  bool _inFlight = false;
  bool _loading = true;
  List<GpuReading> _gpus = const [];
  int _cores = 0;
  int _running = 0;
  int _total = 0;
  String _note = '';
  DateTime? _updatedAt;

  @override
  void initState() {
    super.initState();
    for (final load in widget.initial.take(3)) {
      final value = double.tryParse('$load');
      if (value == null) continue;
      if (_one.isEmpty) {
        _one.add(value);
      } else if (_five.isEmpty) {
        _five.add(value);
      } else {
        _fifteen.add(value);
      }
    }
    _sample();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _sample() async {
    if (_inFlight) return;
    _inFlight = true;
    _timer?.cancel();
    _timer = null;
    try {
      final result =
          await widget.api
                  .call({'op': 'shell', 'command': loadProbeCommand})
                  .timeout(const Duration(seconds: 35))
              as Map<String, dynamic>;
      if (!mounted) return;
      if (result['timed_out'] == true) {
        throw StateError('采样命令超时');
      }
      final sample = parseLoadSample('${result['stdout'] ?? ''}');
      if (!mounted) return;
      setState(() {
        _gpus = sample.gpus;
        if (sample.available) {
          _push(_one, sample.one);
          _push(_five, sample.five);
          _push(_fifteen, sample.fifteen);
          if (sample.cores > 0) _cores = sample.cores;
          _running = sample.running;
          _total = sample.total;
        }
        _note = sample.note;
        _updatedAt = DateTime.now();
        _loading = false;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _gpus = const [];
          _note = '负载采样失败：$error';
          _loading = false;
        });
      }
    } finally {
      _inFlight = false;
      if (mounted) _timer = Timer(_interval, _sample);
    }
  }

  void _push(List<double> history, double value) {
    history.add(value);
    while (history.length > _historyLength) {
      history.removeAt(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final english = _english(context);
    final secondary = TextStyle(color: colors.onSurfaceVariant, fontSize: 11);
    final cores = _cores > 0 ? '$_cores' : '—';
    final peak = [..._one, ..._five, ..._fifteen].fold<double>(.5, max);
    final showLimit = _cores > 0 && _cores <= peak * 2.5;
    final limit = showLimit ? _cores.toDouble() : 0.0;
    final seconds = _historyLength * _interval.inSeconds;
    return _MonitorCard(
      title: '系统负载',
      icon: Icons.monitor_heart_outlined,
      detail: Row(
        children: [
          Flexible(
            child: Text(
              english ? '$cores cores' : '核心 $cores',
              style: secondary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_total > 0) ...[
            const SizedBox(width: 10),
            Flexible(
              flex: 2,
              child: Text(
                english
                    ? 'Running $_running/$_total'
                    : '运行队列 $_running/$_total',
                style: secondary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ],
      ),
      updatedAt: _updatedAt,
      onRefresh: _loading ? null : _sample,
      child: Column(
        children: [
          _MonitorSplit(
            minWidth: 436,
            fraction: .475,
            chart: _MonitorChart(
              caption: english ? 'Last $seconds s' : '最近 $seconds 秒趋势',
              legend: _cores == 0
                  ? ''
                  : english
                  ? '$_cores cores'
                  : showLimit
                  ? '虚线为 $_cores 核上限'
                  : '$_cores 核上限',
              series: [
                (_fifteen, colors.monitorTeal),
                (_five, colors.monitorOrange),
                (_one, colors.primary),
              ],
              // Keep overload peaks visible above the reference line.
              maximum: max(peak, limit) * 1.12,
              reference: limit,
            ),
            values: Column(
              children: [
                _loadBar(1, _one.lastOrNull, colors.primary),
                _loadBar(5, _five.lastOrNull, colors.monitorOrange),
                _loadBar(15, _fifteen.lastOrNull, colors.monitorTeal),
              ],
            ),
          ),
          for (final gpu in _gpus) ...[
            const Divider(height: 20),
            Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 14,
                runSpacing: 6,
                children: [
                  Text(
                    'GPU ${gpu.index} · ${gpu.name}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Text(
                    '${english ? "Usage" : "利用率"}  ${gpu.utilization == null ? "—" : "${gpu.utilization!.toStringAsFixed(0)}%"}',
                  ),
                  if (gpu.temperature case final temp?)
                    Text('${temp.toStringAsFixed(0)} °C'),
                  if (gpu.watts case final watts?)
                    Text('${watts.toStringAsFixed(1)} W'),
                  if (gpu.used != null && gpu.total != null)
                    Text(
                      '${english ? "VRAM" : "显存"}  ${gpu.used!.round()} / ${gpu.total!.round()} MiB',
                    ),
                ],
              ),
            ),
            if (gpu.utilization case final usage?) ...[
              const SizedBox(height: 7),
              _monitorBar(
                colors,
                (usage / 100).clamp(0.0, 1.0),
                colors.monitorTeal,
              ),
            ],
          ],
          if (_note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _CopyableText(
                _note,
                style: TextStyle(color: colors.monitorRed, fontSize: 11),
              ),
            ),
        ],
      ),
    );
  }

  Widget _loadBar(int minutes, double? value, Color color) {
    final colors = Theme.of(context).colorScheme;
    final ratio = _cores > 0 && value != null ? value / _cores : null;
    final over = ratio != null && ratio >= 1;
    return SizedBox(
      height: 31,
      child: Row(
        children: [
          DecoratedBox(
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            child: const SizedBox.square(dimension: 7),
          ),
          const SizedBox(width: 6),
          SizedBox(
            width: 52,
            child: Text(
              _english(context) ? '$minutes min' : '$minutes 分钟',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ),
          SizedBox(
            width: 42,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                value == null ? '—' : formatLoad(value),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _monitorBar(colors, ratio, over ? colors.monitorRed : color),
          ),
          const SizedBox(width: 4),
          SizedBox(
            width: 42,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(
                value == null ? '—' : formatLoadPercent(value, _cores),
                style: TextStyle(
                  fontSize: 12,
                  color: over ? colors.monitorRed : colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
