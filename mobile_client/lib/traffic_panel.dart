part of 'main.dart';

/// A failed traffic probe must not prevent serverstatus from refreshing.
class _TrafficSampler extends ChangeNotifier {
  _TrafficSampler(this.api);
  final ServerApi? api;
  final history = <TrafficSnapshot>[];
  Timer? _timer;
  int _epoch = 0;
  bool _active = false, _sampling = false;
  String? error;

  void setActive(bool active) {
    if (active == _active) return;
    _active = active;
    _epoch++;
    _timer?.cancel();
    history.clear();
    error = null;
    if (!active) return;
    if (api == null) {
      history.addAll(_demoTraffic());
      return;
    }
    sample();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => sample());
  }

  Future<void> sample() async {
    if (!_active || _sampling || api == null) return;
    _sampling = true;
    final epoch = _epoch;
    try {
      final result = await api!.call({
        'op': 'shell',
        'command': trafficCommand,
      });
      if (epoch != _epoch) return;
      if (result['timed_out'] == true || result['code'] != 0) {
        throw const FormatException('无法读取服务器网卡计数');
      }
      final output = result['stdout'] as String;
      if (output.length >= 1024 * 1024) {
        throw const FormatException('服务器返回的网卡数据过长');
      }
      final next = TrafficSnapshot.parse(output);
      if (history.isNotEmpty) {
        final previous = history.last;
        final elapsed = next.uptime - previous.uptime;
        // A rapid manual refresh should not erase a valid trend.
        if (elapsed >= 0 && elapsed < .5) return;
        if (next.rateSince(previous) == null) history.clear();
      }
      history.add(next);
      // One extra baseline for the first visible rate.
      while (history.length > 2 && next.uptime - history[1].uptime > 60) {
        history.removeAt(0);
      }
      error = null;
    } catch (e) {
      if (epoch != _epoch) return;
      history.clear();
      error = e is FormatException ? e.message : '请检查连接与服务权限';
    } finally {
      _sampling = false;
      if (_active) {
        if (epoch == _epoch) {
          notifyListeners();
        } else {
          // The tab reopened while a previous request was in flight.
          unawaited(sample());
        }
      }
    }
  }

  @override
  void dispose() {
    setActive(false);
    super.dispose();
  }
}

Iterable<TrafficSnapshot> _demoTraffic() sync* {
  var rx = 8724152320, tx = 2308544921;
  const speeds = [
    440,
    380,
    590,
    450,
    520,
    710,
    980,
    580,
    420,
    920,
    1380,
    890,
    530,
    670,
    360,
    480,
    860,
    1420,
    1760,
    1140,
    1280,
  ];
  for (var i = 0; i < speeds.length; i++) {
    rx += speeds[i] * 3072;
    tx += speeds[(i + 4) % speeds.length] * 1024;
    yield TrafficSnapshot(
      uptime: 1000 + i * 3.0,
      interfaces: {'eth0': (rx: rx, tx: tx)},
    );
  }
}

typedef _TrafficPoint = ({double time, TrafficRate rate});

class _TrafficPanel extends StatefulWidget {
  const _TrafficPanel({required this.sampler});
  final _TrafficSampler sampler;
  @override
  State<_TrafficPanel> createState() => _TrafficPanelState();
}

class _TrafficPanelState extends State<_TrafficPanel> {
  String selected = '';

  Widget metric(
    String label,
    IconData icon,
    Color color,
    double? rate,
    int? bytes,
  ) => Expanded(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(color: color, fontWeight: FontWeight.w600),
            ),
          ],
        ),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            rate == null ? '—' : '${formatTrafficBytes(rate)}/s',
            style: heading,
          ),
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            bytes == null ? '累计 —' : '累计 ${formatTrafficBytes(bytes)}',
            style: const TextStyle(fontSize: 12, color: Colors.blueGrey),
          ),
        ),
      ],
    ),
  );

  Widget picker(List<String> names, String current) {
    final label = Text(
      current.isNotEmpty
          ? current
          : names.length == 1
          ? names.first
          : '全部网卡',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 13, color: blue),
    );
    if (names.length < 2) return label;
    return PopupMenuButton<String>(
      tooltip: '选择网卡',
      initialValue: current,
      onSelected: (value) => setState(() => selected = value),
      itemBuilder: (_) => [
        const PopupMenuItem(value: '', child: Text('全部网卡')),
        for (final name in names) PopupMenuItem(value: name, child: Text(name)),
      ],
      child: SizedBox(
        height: 42,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: label),
            const Icon(Icons.expand_more, color: blue, size: 18),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.sampler,
    builder: (_, _) {
      final samples = widget.sampler.history;
      final names = samples.isEmpty
          ? <String>[]
          : (samples.last.interfaces.keys.toList()..sort());
      final current = names.contains(selected) ? selected : '';
      final points = <_TrafficPoint>[];
      TrafficSnapshot? previous;
      double peak = 0;
      for (final sample in samples) {
        final snapshot = current.isEmpty
            ? sample
            : TrafficSnapshot(
                uptime: sample.uptime,
                interfaces: {current: sample.interfaces[current]!},
              );
        final rate = snapshot.rateSince(previous);
        if (rate != null) {
          points.add((time: snapshot.uptime, rate: rate));
          if (rate.rx > peak) peak = rate.rx;
          if (rate.tx > peak) peak = rate.tx;
        }
        previous = snapshot;
      }
      final total = previous?.total;
      final rate = points.lastOrNull?.rate;
      final error = widget.sampler.error;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('网络流量', style: heading),
              if (names.isNotEmpty) Flexible(child: picker(names, current)),
            ],
          ),
          const SizedBox(height: 12),
          if (error != null)
            Text(
              '流量暂不可用 · $error',
              style: const TextStyle(color: Colors.blueGrey),
            )
          else ...[
            Row(
              children: [
                metric(
                  '下载',
                  Icons.arrow_downward_rounded,
                  blue,
                  rate?.rx,
                  total?.rx,
                ),
                const SizedBox(width: 12),
                metric(
                  '上传',
                  Icons.arrow_upward_rounded,
                  green,
                  rate?.tx,
                  total?.tx,
                ),
              ],
            ),
            gap,
            SizedBox(
              height: 54,
              child: points.isEmpty
                  ? Center(
                      child: Text(
                        samples.isEmpty ? '正在读取网卡…' : '正在采样，等待下一次读数',
                        style: const TextStyle(
                          color: Colors.blueGrey,
                          fontSize: 12,
                        ),
                      ),
                    )
                  : CustomPaint(painter: _TrafficChart(points, peak)),
            ),
            const SizedBox(height: 6),
            DefaultTextStyle(
              style: const TextStyle(color: Colors.blueGrey, fontSize: 11),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('近 60 秒'),
                  if (points.isNotEmpty)
                    Flexible(child: Text('峰值 ${formatTrafficBytes(peak)}/s')),
                ],
              ),
            ),
          ],
        ],
      );
    },
  );
}

/// Both series share a scale. Place samples by server uptime, not request count.
class _TrafficChart extends CustomPainter {
  _TrafficChart(this.points, this.peak);
  final List<_TrafficPoint> points;
  final double peak;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()..color = const Color(0xffe6edf6);
    final height = size.height - 8;
    for (var i = 0; i <= 2; i++) {
      final y = 4 + height * i / 2;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    void line(Color color, double Function(TrafficRate) value) {
      final paint = Paint()
        ..color = color
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;
      final path = Path();
      var last = Offset.zero;
      for (final p in points) {
        final dx = (points.last.time - p.time) / 60;
        last = Offset(
          3 + (size.width - 6) * (1 - dx),
          4 + height * (1 - value(p.rate) / (peak > 0 ? peak : 1)),
        );
        if (p == points.first) {
          path.moveTo(last.dx, last.dy);
        } else {
          path.lineTo(last.dx, last.dy);
        }
      }
      canvas.drawPath(path, paint);
      canvas.drawCircle(last, 3, paint..style = PaintingStyle.fill);
    }

    line(blue, (r) => r.rx);
    line(green, (r) => r.tx);
  }

  @override
  bool shouldRepaint(_TrafficChart oldDelegate) => points != oldDelegate.points;
}
