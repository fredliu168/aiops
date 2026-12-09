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

  double get _currentOne => _one.isEmpty ? 0 : _one.last;
  double get _currentFive => _five.isEmpty ? 0 : _five.last;
  double get _currentFifteen => _fifteen.isEmpty ? 0 : _fifteen.last;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              '核心 ${_cores > 0 ? _cores : '—'}',
              style: const TextStyle(color: muted, fontSize: 11),
            ),
            if (_total > 0) ...[
              const SizedBox(width: 12),
              Text(
                '运行队列 $_running/$_total',
                style: const TextStyle(color: muted, fontSize: 11),
              ),
            ],
            const Spacer(),
            if (_updatedAt != null)
              Text(
                _time(_updatedAt!),
                style: const TextStyle(color: muted, fontSize: 11),
              ),
            IconButton(
              tooltip: _ui(context,'立即刷新'),
              onPressed: _loading ? null : _sample,
              icon: const Icon(Icons.refresh, size: 16),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            ),
          ],
        ),
        const SizedBox(height: 8),
        _loadBar('1 分钟', _currentOne, brandBlue),
        const SizedBox(height: 10),
        _loadBar('5 分钟', _currentFive, const Color(0xFFE8A33D)),
        const SizedBox(height: 10),
        _loadBar('15 分钟', _currentFifteen, const Color(0xFF24A443)),
        const SizedBox(height: 14),
        _chart(),
        if (_note.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: _CopyableText(
              _note,
              style: const TextStyle(color: Color(0xFFB4462F), fontSize: 11),
            ),
          ),
      ],
    );
  }

  String _time(DateTime value) =>
      '${value.hour.toString().padLeft(2, '0')}:'
      '${value.minute.toString().padLeft(2, '0')}:'
      '${value.second.toString().padLeft(2, '0')}';

  Widget _loadBar(String label, double value, Color color) {
    final ratio = _cores > 0 ? value / _cores : null;
    final over = ratio != null && ratio >= 1;
    return Row(
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: 52,
          child: Text(
            label,
            style: const TextStyle(color: muted, fontSize: 12),
          ),
        ),
        SizedBox(
          width: 46,
          child: Text(
            formatLoad(value),
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              fontFeatures: [ui.FontFeature.tabularFigures()],
            ),
          ),
        ),
        SizedBox(
          width: 52,
          child: Text(
            formatLoadPercent(value, _cores),
            textAlign: TextAlign.right,
            style: TextStyle(
              fontSize: 11,
              color: over ? const Color(0xFFD64545) : muted,
              fontWeight: over ? FontWeight.w700 : FontWeight.w400,
              fontFeatures: const [ui.FontFeature.tabularFigures()],
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
              value: ratio?.clamp(0.0, 1.0),
              minHeight: 8,
              color: over ? const Color(0xFFD64545) : color,
              backgroundColor: const Color(0xFFE9EEF7),
            ),
          ),
        ),
      ],
    );
  }

  Widget _chart() {
    var peak = 0.5;
    for (final value in [..._one, ..._five, ..._fifteen]) {
      if (value > peak) peak = value;
    }
    final reference = _cores > 0 ? _cores.toDouble() : 0.0;
    // 上限远高于当前负载时按数据缩放，让趋势可读；接近上限时把上限画进图里。
    final showReference = reference > 0 && reference <= peak * 2.5;
    final maximum = (showReference ? reference : peak) * 1.15;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              '最近 ${_historyLength * _interval.inSeconds} 秒趋势',
              style: const TextStyle(color: muted, fontSize: 11),
            ),
            const Spacer(),
            if (reference > 0)
              Text(
                showReference ? '虚线为 $_cores 核上限' : '$_cores 核上限',
                style: const TextStyle(color: muted, fontSize: 11),
              ),
          ],
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 86,
          width: double.infinity,
          child: CustomPaint(
            painter: _LoadSparkline(
              one: List.of(_one),
              five: List.of(_five),
              fifteen: List.of(_fifteen),
              maximum: maximum <= 0 ? 1 : maximum,
              reference: showReference ? reference : 0,
            ),
          ),
        ),
      ],
    );
  }
}

/// 1 / 5 / 15 分钟负载的趋势折线图。
class _LoadSparkline extends CustomPainter {
  _LoadSparkline({
    required this.one,
    required this.five,
    required this.fifteen,
    required this.maximum,
    required this.reference,
  });

  final List<double> one;
  final List<double> five;
  final List<double> fifteen;
  final double maximum;

  /// 核心数对应的负载值；大于 0 时画一条上限参考线。
  final double reference;

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    final grid = ui.Paint()
      ..color = const Color(0xFFE6EBF4)
      ..strokeWidth = 1;
    for (var i = 1; i < 4; i++) {
      final y = size.height * i / 4;
      canvas.drawLine(ui.Offset(0, y), ui.Offset(size.width, y), grid);
    }
    if (reference > 0 && reference <= maximum) {
      final y = size.height - reference / maximum * size.height;
      final dashed = ui.Paint()
        ..color = const Color(0xFFD64545).withValues(alpha: 0.55)
        ..strokeWidth = 1;
      for (var x = 0.0; x < size.width; x += 8) {
        final end = x + 4 > size.width ? size.width : x + 4;
        canvas.drawLine(ui.Offset(x, y), ui.Offset(end, y), dashed);
      }
    }
    _line(canvas, size, fifteen, const Color(0xFF24A443));
    _line(canvas, size, five, const Color(0xFFE8A33D));
    _line(canvas, size, one, brandBlue);
  }

  void _line(
    ui.Canvas canvas,
    ui.Size size,
    List<double> values,
    ui.Color color,
  ) {
    if (values.length < 2) return;
    final step = size.width / (values.length - 1);
    final path = ui.Path();
    for (var i = 0; i < values.length; i++) {
      final ratio = (values[i] / maximum).clamp(0.0, 1.0);
      final point = ui.Offset(i * step, size.height - ratio * size.height);
      if (i == 0) {
        path.moveTo(point.dx, point.dy);
      } else {
        path.lineTo(point.dx, point.dy);
      }
    }
    canvas.drawPath(
      path,
      ui.Paint()
        ..color = color
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..strokeJoin = ui.StrokeJoin.round
        ..strokeCap = ui.StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _LoadSparkline oldDelegate) =>
      oldDelegate.one != one ||
      oldDelegate.five != five ||
      oldDelegate.fifteen != fifteen ||
      oldDelegate.maximum != maximum ||
      oldDelegate.reference != reference;
}
