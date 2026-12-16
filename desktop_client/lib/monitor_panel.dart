part of 'main.dart';

// The sidebar layout has no desktop title bar.
class _MonitorBanner extends StatelessWidget {
  const _MonitorBanner({required this.server, required this.onBack});
  final ServerProfile server;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    final name = server.name.isEmpty ? server.origin : server.name;
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Monitor',
                  style: TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -.4,
                  ),
                ),
                Text(
                  '$name · ${_english(context) ? 'Encrypted connection' : '本地客户端加密连接'}',
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          TextButton.icon(
            onPressed: onBack,
            icon: const Icon(Icons.chevron_left_rounded, size: 17),
            label: const _UiLabel('返回服务器', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

class _OverviewPanel extends StatefulWidget {
  const _OverviewPanel({
    super.key,
    required this.api,
    required this.data,
    required this.onRefresh,
  });

  final ServerApi api;
  final Map<String, dynamic> data;
  final Future<void> Function() onRefresh;

  @override
  State<_OverviewPanel> createState() => _OverviewPanelState();
}

class _OverviewPanelState extends State<_OverviewPanel> {
  final _load = GlobalKey<_LoadPanelState>();
  final _network = GlobalKey<_NetworkPanelState>();
  bool _refreshing = false;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await Future.wait([
        widget.onRefresh(),
        if (_load.currentState case final load?) load._sample(),
        if (_network.currentState case final network?) network._sample(),
      ]);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = _macPanelTheme(Theme.of(context));
    final night = theme.brightness == Brightness.dark;
    final framed =
        context.getInheritedWidgetOfExactType<_DesktopWindowTitleScope>() !=
        null;
    // In dark mode the elevated panels are lighter than the workspace.
    final base = theme.colorScheme;
    final colors = night
        ? base.copyWith(
            surface: base.surfaceContainerLow,
            surfaceContainerLow: base.surface,
          )
        : base;
    return Theme(
      data: theme.copyWith(colorScheme: colors),
      child: Material(
        key: const ValueKey('monitor-panel'),
        color: colors.surfaceContainerLow,
        clipBehavior: Clip.antiAlias,
        borderRadius: framed ? BorderRadius.zero : BorderRadius.circular(12),
        textStyle: theme.textTheme.bodyMedium?.copyWith(
          fontSize: 12,
          height: 1.2,
          color: colors.onSurface,
          letterSpacing: 0,
          fontFeatures: const [ui.FontFeature.tabularFigures()],
        ),
        child: Column(
          children: [
            _MonitorToolbar(
              data: widget.data,
              onRefresh: _refreshing ? null : _refresh,
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: _refresh,
                // Keep both samplers mounted when the window is short or narrow.
                child: SingleChildScrollView(
                  primary: false,
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final width = constraints.maxWidth;
                            final sideBySide = width >= 776;
                            final resources = sideBySide
                                ? (width * .38).clamp(300.0, 500.0)
                                : width;
                            return Wrap(
                              spacing: 10,
                              runSpacing: 10,
                              children: [
                                SizedBox(
                                  width: sideBySide
                                      ? width - resources - 10
                                      : width,
                                  child: _LoadPanel(
                                    key: _load,
                                    api: widget.api,
                                    initial:
                                        widget.data['load'] as List<dynamic>? ??
                                        const [],
                                  ),
                                ),
                                SizedBox(
                                  width: resources,
                                  child: _MonitorResources(data: widget.data),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                      _NetworkPanel(key: _network, api: widget.api),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MonitorToolbar extends StatelessWidget {
  const _MonitorToolbar({required this.data, required this.onRefresh});
  final Map<String, dynamic> data;
  final VoidCallback? onRefresh;

  String _uptime(bool english) {
    final value = double.tryParse('${data['uptime']}');
    if (value == null || !value.isFinite || value < 0) return '—';
    final duration = Duration(seconds: value.floor());
    final days = duration.inDays;
    final hours = duration.inHours % 24;
    final minutes = duration.inMinutes % 60;
    return english
        ? '${days}d ${hours}h ${minutes}m'
        : '$days 天 $hours 小时 $minutes 分';
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final name = '${data['host'] ?? '—'}';
    final kernel = '${_ui(context, '系统内核')}  ${data['kernel'] ?? '—'}';
    final uptime = _uptime(_english(context));
    final label = '${_ui(context, '运行时间')}  $uptime';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(
          bottom: BorderSide(color: colors.outlineVariant, width: .5),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, box) => Row(
          children: [
            Image.asset(
              'assets/macos-icons/overview.png',
              width: 33,
              height: 33,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Tooltip(
                message: '$name\n$kernel',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      kernel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              Icons.schedule_rounded,
              size: 14,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Tooltip(
              message: label,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: box.maxWidth < 460 ? box.maxWidth * .32 : 205,
                ),
                child: Text(
                  box.maxWidth < 460 ? uptime : label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ),
            ),
            Container(
              width: 1,
              height: 16,
              margin: const EdgeInsets.symmetric(horizontal: 10),
              color: colors.outlineVariant,
            ),
            IconButton(
              key: const ValueKey('monitor-refresh'),
              tooltip: _ui(context, '立即刷新'),
              onPressed: onRefresh,
              icon: onRefresh == null
                  ? const SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    )
                  : const Icon(Icons.refresh_rounded, size: 19),
            ),
          ],
        ),
      ),
    );
  }
}

class _MonitorResources extends StatelessWidget {
  const _MonitorResources({required this.data});
  final Map<String, dynamic> data;

  @override
  Widget build(BuildContext context) {
    final memory = data['memory'] as num?;
    final available = data['available'] as num?;
    final colors = Theme.of(context).colorScheme;
    return _MonitorCard(
      title: '资源使用',
      icon: Icons.donut_large_rounded,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          _resource(
            context,
            '内存',
            Icons.memory_rounded,
            colors.monitorPurple,
            memory == null || available == null ? null : memory - available,
            memory,
          ),
          const SizedBox(height: 14),
          _resource(
            context,
            '磁盘',
            Icons.storage_rounded,
            colors.monitorTeal,
            data['diskUsed'] as num?,
            data['disk'] as num?,
          ),
        ],
      ),
    );
  }

  Widget _resource(
    BuildContext context,
    String label,
    IconData icon,
    Color color,
    num? used,
    num? total,
  ) {
    final ratio = used == null || total == null || total <= 0
        ? null
        : (used / total).clamp(0.0, 1.0);
    final colors = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(icon, size: 16, color: color),
            const SizedBox(width: 6),
            _UiLabel(
              label,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                ratio == null
                    ? '—'
                    : '${formatBytes(used)} / ${formatBytes(total)}',
                style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
              ),
            ),
            const SizedBox(width: 10),
            Text(
              ratio == null ? '—' : '${(ratio * 100).round()}%',
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
            ),
          ],
        ),
        const SizedBox(height: 7),
        _monitorBar(colors, ratio, color, height: 7),
      ],
    );
  }
}

extension _MonitorColors on ColorScheme {
  bool get _night => brightness == Brightness.dark;
  Color get monitorPurple =>
      _night ? const Color(0xffbf96ff) : const Color(0xff9461e9);
  Color get monitorTeal =>
      _night ? const Color(0xff4bd4b3) : const Color(0xff00a686);
  Color get monitorOrange =>
      _night ? const Color(0xffffac55) : const Color(0xffef8723);
  // Small rate labels need more contrast than their graph strokes.
  Color get downloadText => _night ? primary : const Color(0xff0064ce);
  Color get uploadText => _night ? monitorOrange : const Color(0xffad5000);
  Color get monitorRed =>
      _night ? const Color(0xffff7870) : const Color(0xffc93630);
}

Widget _monitorBar(
  ColorScheme colors,
  double? ratio,
  Color color, {
  double height = 5,
}) => LinearProgressIndicator(
  value: ratio?.clamp(0.0, 1.0) ?? 0,
  minHeight: height,
  borderRadius: BorderRadius.circular(height),
  color: color,
  backgroundColor: colors.onSurface.withValues(alpha: .085),
);

String _monitorTime(DateTime value) =>
    '${value.hour.toString().padLeft(2, '0')}:'
    '${value.minute.toString().padLeft(2, '0')}:'
    '${value.second.toString().padLeft(2, '0')}';

class _MonitorCard extends StatelessWidget {
  const _MonitorCard({
    required this.title,
    required this.icon,
    required this.child,
    this.detail,
    this.updatedAt,
    this.onRefresh,
  });
  final String title;
  final IconData icon;
  final Widget child;
  final Widget? detail;
  final DateTime? updatedAt;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 9, 14, 13),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        color: colors.surface,
        border: Border.all(color: colors.outlineVariant, width: .6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 28,
            child: Row(
              children: [
                Icon(icon, size: 17, color: colors.primary),
                const SizedBox(width: 6),
                _UiLabel(
                  title,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(child: detail ?? const SizedBox.shrink()),
                if (updatedAt != null)
                  Text(
                    _monitorTime(updatedAt!),
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                if (onRefresh != null)
                  IconButton(
                    onPressed: onRefresh,
                    tooltip: _ui(context, '立即刷新'),
                    icon: const Icon(Icons.refresh_rounded, size: 15),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 94),
            child: child,
          ),
        ],
      ),
    );
  }
}

/// Stack below the breakpoint without remounting the content on resize.
class _MonitorSplit extends StatelessWidget {
  const _MonitorSplit({
    required this.chart,
    required this.values,
    required this.minWidth,
    required this.fraction,
  });
  final Widget chart, values;
  final double minWidth, fraction;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final wide = box.maxWidth >= minWidth;
      final chartWidth = wide ? (box.maxWidth - 22) * fraction : box.maxWidth;
      return Wrap(
        spacing: 22,
        runSpacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          SizedBox(width: chartWidth, child: chart),
          SizedBox(
            width: wide ? box.maxWidth - chartWidth - 22 : box.maxWidth,
            child: values,
          ),
        ],
      );
    },
  );
}

class _MonitorChart extends StatelessWidget {
  const _MonitorChart({
    required this.series,
    required this.caption,
    required this.legend,
    required this.maximum,
    this.reference = 0,
  });

  final List<(List<double>, Color)> series;
  final String caption, legend;
  final double maximum, reference;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final style = TextStyle(fontSize: 11, color: colors.onSurfaceVariant);
    return Column(
      children: [
        RepaintBoundary(
          child: SizedBox(
            width: double.infinity,
            height: 74,
            child: CustomPaint(
              painter: _MonitorPlot(
                series: series,
                maximum: maximum,
                reference: reference,
                grid: colors.onSurface.withValues(alpha: .085),
                background: colors.surface,
              ),
            ),
          ),
        ),
        const SizedBox(height: 5),
        Row(
          children: [
            Expanded(
              child: Text(
                caption,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
            Text(legend, style: style),
          ],
        ),
      ],
    );
  }
}

/// A common time-series grid for load and traffic. Only plot actual samples.
class _MonitorPlot extends CustomPainter {
  const _MonitorPlot({
    required this.series,
    required this.maximum,
    required this.reference,
    required this.grid,
    required this.background,
  });
  final List<(List<double>, Color)> series;
  final double maximum, reference;
  final Color grid, background;

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    final bounds = (Offset.zero & size).deflate(3);
    if (bounds.isEmpty) return;
    final rule = ui.Paint()
      ..color = grid
      ..strokeWidth = .7;
    for (var i = 0; i <= 4; i++) {
      final y = bounds.top + bounds.height * i / 4;
      canvas.drawLine(Offset(bounds.left, y), Offset(bounds.right, y), rule);
    }
    for (var i = 0; i <= 8; i++) {
      final x = bounds.left + bounds.width * i / 8;
      canvas.drawLine(Offset(x, bounds.top), Offset(x, bounds.bottom), rule);
    }
    double y(double value) =>
        bounds.bottom - (value / maximum).clamp(0.0, 1.0) * bounds.height;
    if (reference > 0) {
      rule.color = const Color(0x99ff453a);
      for (var x = bounds.left; x < bounds.right; x += 7) {
        canvas.drawLine(
          Offset(x, y(reference)),
          Offset(min(x + 4, bounds.right), y(reference)),
          rule,
        );
      }
    }
    for (final (values, color) in series) {
      if (values.isEmpty) continue;
      final end = Offset(bounds.right, y(values.last));
      if (values.length > 1) {
        final line = ui.Path()..moveTo(bounds.left, y(values.first));
        final step = bounds.width / (values.length - 1);
        for (var i = 1; i < values.length; i++) {
          line.lineTo(bounds.left + step * i, y(values[i]));
        }
        final fill = ui.Path.from(line)
          ..lineTo(bounds.right, bounds.bottom)
          ..lineTo(bounds.left, bounds.bottom)
          ..close();
        canvas.drawPath(
          fill,
          ui.Paint()
            ..shader = ui.Gradient.linear(bounds.topLeft, bounds.bottomLeft, [
              color.withValues(alpha: .21),
              color.withValues(alpha: .015),
            ]),
        );
        canvas.drawPath(
          line,
          ui.Paint()
            ..color = color
            ..style = ui.PaintingStyle.stroke
            ..strokeJoin = ui.StrokeJoin.round
            ..strokeWidth = 1.6,
        );
      }
      canvas.drawCircle(end, 3.3, ui.Paint()..color = background);
      canvas.drawCircle(end, 2.4, ui.Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_MonitorPlot old) =>
      old.series != series ||
      old.maximum != maximum ||
      old.reference != reference ||
      old.background != background ||
      old.grid != grid;
}
