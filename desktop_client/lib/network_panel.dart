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
  static const _rowHeight = 28.0;
  static const _headerHeight = 26.0;

  final _tracker = ProcessTrafficTracker();
  final _search = TextEditingController();
  bool _showNotes = false;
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
    _search.dispose();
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

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final query = _search.text.trim().toLowerCase();
    final rows = sortProcessTraffic(
      query.isEmpty
          ? _rows
          : _rows
                .where(
                  (row) =>
                      row.name.toLowerCase().contains(query) ||
                      row.user.toLowerCase().contains(query) ||
                      (row.pid != 0 && row.pid.toString().contains(query)),
                )
                .toList(),
      column: _sortColumn,
      ascending: _ascending,
    );
    final peak = [..._downloadHistory, ..._uploadHistory].fold<double>(0, max);
    final seconds = _historyLength * _interval.inSeconds;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
          child: _MonitorCard(
            title: '网络传输',
            icon: Icons.swap_vert_rounded,
            updatedAt: _updatedAt,
            onRefresh: _loading ? null : _sample,
            child: _MonitorSplit(
              minWidth: 680,
              fraction: .39,
              chart: _MonitorChart(
                caption: _english(context)
                    ? 'Last $seconds s'
                    : '最近 $seconds 秒趋势',
                legend: '${_ui(context, '峰值')} ${formatRate(peak)}',
                series: [
                  (_uploadHistory, colors.monitorOrange),
                  (_downloadHistory, colors.primary),
                ],
                maximum: max(1024, peak * 1.1),
              ),
              values: _summary(),
            ),
          ),
        ),
        Material(
          color: colors.surface,
          textStyle: DefaultTextStyle.of(context).style,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Divider(color: colors.outlineVariant, thickness: .5, height: 1),
              _processToolbar(rows.length),
              _table(rows, filtering: query.isNotEmpty),
              _footnote(),
            ],
          ),
        ),
      ],
    );
  }

  Widget _summary() {
    final colors = Theme.of(context).colorScheme;
    final sampling = _downloadHistory.length < 2;
    String rate(double value) =>
        sampling ? _ui(context, '采样中') : formatRate(value);
    String packets(double value) => sampling ? '—' : formatCount(value.round());
    return LayoutBuilder(
      builder: (context, box) {
        final columns = box.maxWidth < 410 ? 2 : 4;
        final width = box.maxWidth / columns;
        Widget metric(
          String title,
          String value, {
          Color? color,
          IconData? icon,
        }) {
          return SizedBox(
            width: width,
            child: Padding(
              padding: const EdgeInsets.only(left: 6, right: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (icon != null) ...[
                        Icon(icon, size: 13, color: color),
                        const SizedBox(width: 3),
                      ],
                      Flexible(
                        child: Text(
                          _ui(context, title),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.onSurfaceVariant,
                            fontSize: 11,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  SizedBox(
                    height: 18,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _reading == null && !_loading ? '—' : value,
                        style: TextStyle(
                          fontSize: color == null ? 13 : 14,
                          fontWeight: FontWeight.w600,
                          color: color,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        return Wrap(
          runSpacing: 12,
          children: [
            metric(
              '下载',
              rate(_download),
              color: colors.downloadText,
              icon: Icons.arrow_downward_rounded,
            ),
            metric('接收数据', formatBytes(_received)),
            metric('收包', formatCount(_receivedPackets)),
            metric('收包/秒', packets(_packetsInRate)),
            metric(
              '上传',
              rate(_upload),
              color: colors.uploadText,
              icon: Icons.arrow_upward_rounded,
            ),
            metric('发送数据', formatBytes(_sent)),
            metric('发包', formatCount(_sentPackets)),
            metric('发包/秒', packets(_packetsOutRate)),
          ],
        );
      },
    );
  }

  Widget _processToolbar(int count) {
    final colors = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(7),
      borderSide: BorderSide.none,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    _ui(context, '按进程统计上传与下载'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: colors.onSurface.withValues(alpha: .065),
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Align(
              alignment: Alignment.centerRight,
              child: SizedBox(
                width: 218,
                child: TextField(
                  key: const ValueKey('monitor-search'),
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  style: TextStyle(
                    fontSize: 12,
                    letterSpacing: 0,
                    color: colors.onSurface,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: true,
                    fillColor: colors.onSurface.withValues(alpha: .065),
                    border: border,
                    enabledBorder: border,
                    focusedBorder: border.copyWith(
                      borderSide: BorderSide(color: colors.primary),
                    ),
                    contentPadding: const EdgeInsets.symmetric(vertical: 7),
                    hintText: _ui(context, '搜索进程、用户或 PID'),
                    hintStyle: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                    prefixIconConstraints: const BoxConstraints.tightFor(
                      width: 28,
                      height: 28,
                    ),
                    suffixIconConstraints: const BoxConstraints.tightFor(
                      width: 26,
                      height: 28,
                    ),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: _ui(context, '清除搜索'),
                            onPressed: () => setState(_search.clear),
                            icon: const Icon(Icons.cancel_rounded, size: 15),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // Keep names and numerical columns aligned, even with a horizontal scrollbar.
  static const _columns = [
    ('进程名', ProcessColumn.name, 0.0),
    ('用户', ProcessColumn.user, 100.0),
    ('PID', ProcessColumn.pid, 66.0),
    ('发送', ProcessColumn.sentBytes, 92.0),
    ('接收', ProcessColumn.receivedBytes, 92.0),
    ('发送包', ProcessColumn.sentPackets, 90.0),
    ('接收包', ProcessColumn.receivedPackets, 90.0),
    ('下载', ProcessColumn.receiveRate, 96.0),
    ('上传', ProcessColumn.sendRate, 96.0),
  ];

  Widget _table(List<ProcessTraffic> rows, {required bool filtering}) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      children: [
        LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            primary: false,
            child: SizedBox(
              width: max(860, constraints.maxWidth),
              child: Column(
                children: [
                  Container(
                    height: _headerHeight,
                    decoration: BoxDecoration(
                      color: colors.onSurface.withValues(alpha: .035),
                      border: Border.symmetric(
                        horizontal: BorderSide(
                          color: colors.outlineVariant,
                          width: .6,
                        ),
                      ),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: _cells(null),
                  ),
                  if (rows.isNotEmpty)
                    SizedBox(
                      height: min(9, rows.length) * _rowHeight,
                      child: ListView.builder(
                        primary: false,
                        padding: EdgeInsets.zero,
                        itemCount: rows.length,
                        itemExtent: _rowHeight,
                        itemBuilder: (context, index) => Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          color: index.isOdd
                              ? colors.onSurface.withValues(alpha: .035)
                              : null,
                          child: _cells(rows[index]),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 22),
            child: _UiLabel(
              _loading
                  ? '正在读取进程流量…'
                  : _reading?.socketToolAvailable == false || _error != null
                  ? '暂无可用的进程流量数据'
                  : filtering
                  ? '没有匹配项'
                  : '当前没有活动连接（TCP / UDP）',
              style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
            ),
          ),
      ],
    );
  }

  Widget _cells(ProcessTraffic? row) => Row(
    children: [
      for (final (title, column, width) in _columns)
        if (width == 0)
          Expanded(
            child: row == null ? _header(title, column) : _cell(row, column),
          )
        else
          SizedBox(
            width: width,
            child: row == null ? _header(title, column) : _cell(row, column),
          ),
    ],
  );

  bool _left(int column) =>
      column == ProcessColumn.name || column == ProcessColumn.user;

  Widget _header(String label, int column) {
    final colors = Theme.of(context).colorScheme;
    final active = column == _sortColumn;
    return InkWell(
      onTap: () => _sortBy(column),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: Row(
          mainAxisAlignment: _left(column)
              ? MainAxisAlignment.start
              : MainAxisAlignment.end,
          children: [
            Flexible(
              child: Text(
                _ui(context, label),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: active ? colors.onSurface : colors.onSurfaceVariant,
                ),
              ),
            ),
            if (active)
              Icon(
                _ascending
                    ? Icons.keyboard_arrow_up_rounded
                    : Icons.keyboard_arrow_down_rounded,
                size: 14,
                color: colors.primary,
              ),
          ],
        ),
      ),
    );
  }

  Widget _cell(ProcessTraffic row, int column) {
    final colors = Theme.of(context).colorScheme;
    final value = switch (column) {
      ProcessColumn.name => row.name,
      ProcessColumn.user => row.user.isEmpty ? '—' : row.user,
      ProcessColumn.pid => row.pid == 0 ? '—' : '${row.pid}',
      ProcessColumn.sentBytes => formatBytes(row.sentBytes),
      ProcessColumn.receivedBytes => formatBytes(row.receivedBytes),
      ProcessColumn.sentPackets => formatCount(row.sentPackets),
      ProcessColumn.receivedPackets => formatCount(row.receivedPackets),
      ProcessColumn.receiveRate => formatRate(row.receiveRate),
      _ => formatRate(row.sendRate),
    };
    final color = switch (column) {
      ProcessColumn.receiveRate when row.receiveRate > 0 => colors.downloadText,
      ProcessColumn.sendRate when row.sendRate > 0 => colors.uploadText,
      ProcessColumn.user ||
      ProcessColumn.pid ||
      ProcessColumn.receiveRate ||
      ProcessColumn.sendRate => colors.onSurfaceVariant,
      _ => colors.onSurface,
    };
    final text = Text(
      value,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: _left(column) ? TextAlign.left : TextAlign.right,
      style: TextStyle(
        fontSize: 12,
        color: color,
        fontWeight: column == ProcessColumn.name
            ? FontWeight.w500
            : FontWeight.w400,
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5),
      child: _left(column)
          ? Tooltip(
              message: column == ProcessColumn.name
                  ? '$value (PID ${row.pid})'
                  : value,
              child: text,
            )
          : text,
    );
  }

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
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(
          color: Theme.of(context).colorScheme.outlineVariant,
          height: 1,
          thickness: .5,
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context)
                      .colorScheme
                      .onSurfaceVariant,
                  textStyle: const TextStyle(fontSize: 11),
                  minimumSize: const Size(0, 26),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => setState(() => _showNotes = !_showNotes),
                icon: Icon(
                  _showNotes
                      ? Icons.expand_more_rounded
                      : Icons.chevron_right_rounded,
                  size: 15,
                ),
                label: const _UiLabel('统计口径'),
              ),
              if (_showNotes)
                Text(
                  _english(context)
                      ? 'Interface totals come from /proc/net/dev, excluding loopback, container and tunnel interfaces. Process traffic accumulates from active TCP connections reported by ss while Monitor is open.'
                      : '网络汇总来自 /proc/net/dev，包含物理网卡累计流量，不含回环、容器和隧道接口。进程流量从打开 Monitor 时开始按 ss 报告的活动 TCP 连接累计，连接关闭后停止增长。',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 11,
                    height: 1.5,
                  ),
                ),
              for (final note in notes)
                _CopyableText(
                  note,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.monitorRed,
                    fontSize: 11,
                    height: 1.5,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
