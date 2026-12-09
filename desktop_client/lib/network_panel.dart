part of 'main.dart';

/// 概览页「网络传输」卡片：接口汇总 + 进程级上传/下载明细。
class _NetworkPanel extends StatefulWidget {
  const _NetworkPanel({super.key, required this.api});
  final ServerApi api;
  @override
  State<_NetworkPanel> createState() => _NetworkPanelState();
}

class _NetworkPanelState extends State<_NetworkPanel> {
  static const _interval = Duration(seconds: 3);
  static const _historyLength = 40;
  static const _rowHeight = 34.0;
  static const _headerHeight = 38.0;

  final _tracker = ProcessTrafficTracker();
  final _clock = Stopwatch()..start();
  final _downloadHistory = <double>[];
  final _uploadHistory = <double>[];

  Timer? _timer;
  bool _inFlight = false;
  int _previousMicros = 0;
  InterfaceCounters? _previousInterfaces;
  int _received = 0, _sent = 0, _receivedPackets = 0, _sentPackets = 0;
  double _download = 0, _upload = 0;
  double _packetsInRate = 0, _packetsOutRate = 0;
  List<ProcessTraffic> _rows = const [];
  NetworkReading? _reading;
  String? _error;
  bool _loading = true;
  int _sortColumn = ProcessColumn.sentBytes;
  bool _ascending = false;
  DateTime? _updatedAt;

  @override
  void initState() {
    super.initState();
    _sample();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _sample() async {
    // 上一次采样还没结束时不叠加新的探测，避免双链互相覆盖采样间隔。
    if (_inFlight) return;
    _inFlight = true;
    _timer?.cancel();
    _timer = null;
    try {
      final result =
          await widget.api
                  .call({'op': 'shell', 'command': networkProbeCommand})
                  .timeout(const Duration(seconds: 35))
              as Map<String, dynamic>;
      if (!mounted) return;
      if (result['timed_out'] == true) {
        throw StateError('采样命令超时');
      }
      final reading = parseNetworkReading('${result['stdout'] ?? ''}');
      final seconds = _previousMicros == 0
          ? 0.0
          : (_clock.elapsedMicroseconds - _previousMicros) / 1e6;

      var download = 0.0, upload = 0.0;
      var packetsInRate = 0.0, packetsOutRate = 0.0;
      final previous = _previousInterfaces;
      if (previous != null && seconds > 0) {
        final deltaReceived =
            reading.interfaces.receivedBytes - previous.receivedBytes;
        final deltaSent = reading.interfaces.sentBytes - previous.sentBytes;
        final deltaReceivedPackets =
            reading.interfaces.receivedPackets - previous.receivedPackets;
        final deltaSentPackets =
            reading.interfaces.sentPackets - previous.sentPackets;
        if (deltaReceived >= 0) {
          download = deltaReceived / seconds;
        }
        if (deltaSent >= 0) {
          upload = deltaSent / seconds;
        }
        if (deltaReceivedPackets >= 0) {
          packetsInRate = deltaReceivedPackets / seconds;
        }
        if (deltaSentPackets >= 0) {
          packetsOutRate = deltaSentPackets / seconds;
        }
      }

      final rows = _tracker.update(reading.processes, seconds);
      final now = _clock.elapsedMicroseconds;
      if (!mounted) return;
      setState(() {
        _reading = reading;
        _rows = rows;
        _received = reading.interfaces.receivedBytes;
        _sent = reading.interfaces.sentBytes;
        _receivedPackets = reading.interfaces.receivedPackets;
        _sentPackets = reading.interfaces.sentPackets;
        _download = download;
        _upload = upload;
        _packetsInRate = packetsInRate;
        _packetsOutRate = packetsOutRate;
        _updatedAt = DateTime.now();
        _loading = false;
        _error = null;
        _downloadHistory.add(download);
        _uploadHistory.add(upload);
        while (_downloadHistory.length > _historyLength) {
          _downloadHistory.removeAt(0);
        }
        while (_uploadHistory.length > _historyLength) {
          _uploadHistory.removeAt(0);
        }
      });
      _previousInterfaces = reading.interfaces;
      _previousMicros = now;
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = '网络采样失败：$error';
          _loading = false;
        });
      }
    } finally {
      _inFlight = false;
      if (mounted) _timer = Timer(_interval, _sample);
    }
  }

  void _sortBy(int column) {
    setState(() {
      if (_sortColumn == column) {
        _ascending = !_ascending;
      } else {
        _sortColumn = column;
        _ascending =
            column == ProcessColumn.name || column == ProcessColumn.user;
      }
    });
  }

  String _rate(double bytesPerSecond) => formatRate(bytesPerSecond);

  @override
  Widget build(BuildContext context) {
    final rows = sortProcessTraffic(
      _rows,
      column: _sortColumn,
      ascending: _ascending,
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const _UiLabel(
                  '网络传输',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
                ),
                const SizedBox(width: 10),
                _UiLabel(
                  '按进程统计上传与下载',
                  style: TextStyle(color: muted, fontSize: 12),
                ),
                const Spacer(),
                if (_updatedAt != null)
                  Text(
                    '更新于 ${_time(_updatedAt!)}',
                    style: const TextStyle(color: muted, fontSize: 11),
                  ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: _ui(context,'立即刷新'),
                  onPressed: _loading ? null : _sample,
                  icon: const Icon(Icons.refresh, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 12),
            _summary(),
            const SizedBox(height: 16),
            _chart(),
            const SizedBox(height: 14),
            _table(rows),
            const SizedBox(height: 10),
            _footnote(),
          ],
        ),
      ),
    );
  }

  String _time(DateTime value) =>
      '${value.hour.toString().padLeft(2, '0')}:'
      '${value.minute.toString().padLeft(2, '0')}:'
      '${value.second.toString().padLeft(2, '0')}';

  Widget _summary() => Wrap(
    spacing: 34,
    runSpacing: 12,
    crossAxisAlignment: WrapCrossAlignment.start,
    children: [
      _tile('接收数据', formatBytes(_received)),
      _tile('发送数据', formatBytes(_sent)),
      _tile('下载', _loading ? '采样中' : _rate(_download), color: brandBlue),
      _tile(
        '上传',
        _loading ? '采样中' : _rate(_upload),
        color: const Color(0xFFE2554B),
      ),
      _tile('收包', formatCount(_receivedPackets)),
      _tile('发包', formatCount(_sentPackets)),
      _tile('收包/秒', formatCount(_packetsInRate.round())),
      _tile('发包/秒', formatCount(_packetsOutRate.round())),
    ],
  );

  Widget _tile(String label, String value, {Color? color}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(label, style: const TextStyle(color: muted, fontSize: 11)),
      const SizedBox(height: 3),
      Text(
        value,
        style: TextStyle(
          color: color ?? ink,
          fontSize: 15,
          fontWeight: FontWeight.w700,
          fontFeatures: const [ui.FontFeature.tabularFigures()],
        ),
      ),
    ],
  );

  Widget _legend(String label, Color color) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 5),
      Text(label, style: const TextStyle(color: muted, fontSize: 11)),
    ],
  );

  Widget _chart() {
    var peak = 0.0;
    for (final value in [..._downloadHistory, ..._uploadHistory]) {
      if (value > peak) peak = value;
    }
    // 缩放至少留 1 KB/s，避免零流量时曲线贴着底边；文案仍显示真实峰值。
    final maximum = peak < 1024 ? 1024.0 : peak;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            _legend('下载', brandBlue),
            const SizedBox(width: 14),
            _legend('上传', const Color(0xFFE2554B)),
            const Spacer(),
            Text(
              '峰值 ${formatRate(peak)}',
              style: const TextStyle(color: muted, fontSize: 11),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SizedBox(
          height: 68,
          width: double.infinity,
          child: CustomPaint(
            painter: _RateSparkline(
              download: List.of(_downloadHistory),
              upload: List.of(_uploadHistory),
              maximum: maximum,
            ),
          ),
        ),
      ],
    );
  }

  Widget _table(List<ProcessTraffic> rows) {
    final visible = rows.length > 9 ? 9 : rows.length;
    // 窗口很窄时按最小宽度横向滚动，避免列被压扁或溢出。
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: constraints.maxWidth < 820 ? 820 : constraints.maxWidth,
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(color: const Color(0xFFE3E8F1)),
              borderRadius: BorderRadius.circular(12),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                Container(
                  height: _headerHeight,
                  color: const Color(0xFFF4F7FD),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Row(
                    children: [
                      _headerCell('进程名', ProcessColumn.name, expanded: true),
                      _headerCell('用户', ProcessColumn.user, width: 104),
                      _headerCell('PID', ProcessColumn.pid, width: 70),
                      _headerCell('发送', ProcessColumn.sentBytes),
                      _headerCell('接收', ProcessColumn.receivedBytes),
                      _headerCell('发送包', ProcessColumn.sentPackets),
                      _headerCell('接收包', ProcessColumn.receivedPackets),
                      _headerCell('下载', ProcessColumn.receiveRate),
                      _headerCell('上传', ProcessColumn.sendRate),
                    ],
                  ),
                ),
                if (rows.isEmpty)
                  SizedBox(
                    height: 96,
                    child: Center(
                      child: Text(
                        _loading
                            ? '正在读取进程流量…'
                            : _reading?.socketToolAvailable == false
                            ? '暂无可用的进程流量数据'
                            : '当前没有活动连接（TCP / UDP）',
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ),
                  )
                else
                  SizedBox(
                    height: visible * _rowHeight,
                    child: ListView.builder(
                      padding: EdgeInsets.zero,
                      itemCount: rows.length,
                      itemExtent: _rowHeight,
                      itemBuilder: (context, index) =>
                          _row(rows[index], index.isOdd),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _headerCell(
    String label,
    int column, {
    double width = 92,
    bool expanded = false,
  }) {
    final active = _sortColumn == column;
    final content = InkWell(
      onTap: () => _sortBy(column),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          mainAxisAlignment: expanded
              ? MainAxisAlignment.start
              : MainAxisAlignment.end,
          children: [
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: active ? brandBlue : muted,
                ),
              ),
            ),
            if (active) ...[
              const SizedBox(width: 2),
              Icon(
                _ascending ? Icons.arrow_upward : Icons.arrow_downward,
                size: 12,
                color: brandBlue,
              ),
            ],
          ],
        ),
      ),
    );
    return expanded
        ? Expanded(child: content)
        : SizedBox(width: width, child: content);
  }

  Widget _row(ProcessTraffic row, bool zebra) {
    final style = const TextStyle(
      fontSize: 12.5,
      color: ink,
      fontFeatures: [ui.FontFeature.tabularFigures()],
    );
    return Container(
      color: zebra ? const Color(0xFFF9FBFF) : Colors.transparent,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Expanded(
            flex: 4,
            child: Tooltip(
              message: '${row.name}（PID ${row.pid}）',
              waitDuration: const Duration(milliseconds: 600),
              child: Text(
                row.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style.copyWith(
                  color: row.pid == 0 ? muted : ink,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          SizedBox(
            width: 104,
            child: Text(
              row.user.isEmpty ? '—' : row.user,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.copyWith(color: muted, fontSize: 12),
            ),
          ),
          SizedBox(
            width: 70,
            child: Text(
              row.pid == 0 ? '—' : '${row.pid}',
              textAlign: TextAlign.right,
              style: style.copyWith(color: muted, fontSize: 12),
            ),
          ),
          _numberCell(formatBytes(row.sentBytes), style),
          _numberCell(formatBytes(row.receivedBytes), style),
          _numberCell(formatCount(row.sentPackets), style),
          _numberCell(formatCount(row.receivedPackets), style),
          _numberCell(
            formatRate(row.receiveRate),
            style.copyWith(color: row.receiveRate > 0 ? brandBlue : muted),
          ),
          _numberCell(
            formatRate(row.sendRate),
            style.copyWith(
              color: row.sendRate > 0 ? const Color(0xFFE2554B) : muted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _numberCell(String value, TextStyle style) => SizedBox(
    width: 92,
    child: Text(
      value,
      textAlign: TextAlign.right,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    ),
  );

  Widget _footnote() {
    final reading = _reading;
    final notes = <String>[];
    if (_error != null) notes.add(_error!);
    if (reading != null) {
      if (reading.note.isNotEmpty) notes.add(reading.note);
      if (!reading.processToolAvailable && !reading.note.contains('ps')) {
        notes.add('服务端缺少 ps（procps），进程名和系统账号可能为空。');
      }
      final total = _rows.fold<int>(0, (sum, row) => sum + row.totalBytes);
      final unattributed = _rows
          .where((row) => row.pid == 0)
          .fold<int>(0, (sum, row) => sum + row.totalBytes);
      if (total > 0 && unattributed * 5 > total * 4) {
        notes.add(
          '几乎所有连接都无法归属到进程（${unattributed * 100 ~/ total}%）：'
          '需要以 root 运行服务，才能读取其它账号的 socket 归属。',
        );
      } else if (!reading.container &&
          reading.operator.isNotEmpty &&
          reading.operator != 'root') {
        notes.add('当前账号为 ${reading.operator}，部分连接无法归属到进程。');
      }
      if (reading.container && !reading.hostNamespaces) {
        notes.add(
          '服务运行在容器网络命名空间内，只能看到该命名空间里的进程；'
          '宿主机的全量进程流量需要以 --network=host --pid=host 运行服务。',
        );
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 这段口径是常量，不会在运行中变化，可以安全使用 SelectableText。
        SelectableText(
          '统计口径：上方汇总来自 /proc/net/dev，是物理网卡的累计值，不含回环、'
          '容器与隧道接口；进程表来自 ss 的 TCP 活动连接，连接关闭后不再增长，'
          '数字按本次打开概览页后的采样累计。',
          style: TextStyle(color: muted, fontSize: 11, height: 1.5),
        ),
        if (_rows.length > 9)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: _CopyableText(
              '共 ${_rows.length} 个进程有流量，表格按当前排序列显示前 9 个。',
              style: TextStyle(color: muted, fontSize: 11, height: 1.5),
            ),
          ),
        for (final note in notes)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: _CopyableText(
              note,
              style: const TextStyle(
                color: Color(0xFFB4462F),
                fontSize: 11,
                height: 1.5,
              ),
            ),
          ),
      ],
    );
  }
}

/// 下载 / 上传速率的迷你折线图。
class _RateSparkline extends CustomPainter {
  _RateSparkline({
    required this.download,
    required this.upload,
    required this.maximum,
  });

  final List<double> download;
  final List<double> upload;
  final double maximum;

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    final grid = ui.Paint()
      ..color = const Color(0xFFE6EBF4)
      ..strokeWidth = 1;
    for (var i = 1; i < 4; i++) {
      final y = size.height * i / 4;
      canvas.drawLine(ui.Offset(0, y), ui.Offset(size.width, y), grid);
    }
    _line(canvas, size, upload, const Color(0xFFE2554B));
    _line(canvas, size, download, brandBlue);
  }

  void _line(
    ui.Canvas canvas,
    ui.Size size,
    List<double> values,
    ui.Color color,
  ) {
    if (values.length < 2) return;
    final step = size.width / (values.length - 1);
    final path = ui.Path()..moveTo(0, size.height);
    for (var i = 0; i < values.length; i++) {
      final ratio = (values[i] / maximum).clamp(0.0, 1.0);
      path.lineTo(i * step, size.height - ratio * size.height);
    }
    path
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(
      path,
      ui.Paint()
        ..shader = ui.Gradient.linear(
          ui.Offset(0, 0),
          ui.Offset(0, size.height),
          [color.withValues(alpha: 0.22), color.withValues(alpha: 0.02)],
        ),
    );
    final stroke = ui.Path();
    for (var i = 0; i < values.length; i++) {
      final ratio = (values[i] / maximum).clamp(0.0, 1.0);
      final point = ui.Offset(i * step, size.height - ratio * size.height);
      if (i == 0) {
        stroke.moveTo(point.dx, point.dy);
      } else {
        stroke.lineTo(point.dx, point.dy);
      }
    }
    canvas.drawPath(
      stroke,
      ui.Paint()
        ..color = color
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = 1.6
        ..strokeJoin = ui.StrokeJoin.round
        ..strokeCap = ui.StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _RateSparkline oldDelegate) =>
      oldDelegate.download != download ||
      oldDelegate.upload != upload ||
      oldDelegate.maximum != maximum;
}
