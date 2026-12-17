part of 'main.dart';

enum _ContainerAction {
  start('启动', Icons.play_arrow_rounded, green, '将使用现有配置启动此容器。'),
  stop('停止', Icons.stop_rounded, Color(0xffb45309), '容器中的服务将中断，可稍后重新启动。'),
  remove(
    '删除',
    Icons.delete_outline,
    Color(0xffc92b40),
    '容器及其可写层中的数据将被永久删除。镜像和挂载的数据卷会保留。',
  );

  const _ContainerAction(this.label, this.icon, this.color, this.warning);
  final String label, warning;
  final IconData icon;
  final Color color;

  static List<_ContainerAction> forRow(Json row) {
    if (row['ID'] is! String || (row['ID'] as String).isEmpty) return const [];
    return switch (row['State']) {
      'running' || 'restarting' => const [stop],
      'exited' || 'created' => const [start, remove],
      'dead' => const [remove],
      _ => const [],
    };
  }
}

class _ContainerTile extends StatefulWidget {
  const _ContainerTile({
    super.key,
    required this.row,
    required this.pending,
    required this.onAction,
  });
  final Json row;
  final bool pending;
  final ValueChanged<_ContainerAction>? onAction;

  @override
  State<_ContainerTile> createState() => _ContainerTileState();
}

class _ContainerTileState extends State<_ContainerTile>
    with SingleTickerProviderStateMixin {
  static const buttonWidth = 76.0;
  late final reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );

  @override
  void dispose() {
    reveal.dispose();
    super.dispose();
  }

  void close() => reveal.reverse();

  Widget button(_ContainerAction action) => SizedBox(
    width: buttonWidth,
    child: Material(
      color: action.color,
      child: InkWell(
        onTap: widget.onAction == null
            ? null
            : () {
                close();
                widget.onAction!(action);
              },
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(action.icon, color: Colors.white, size: 26),
            const SizedBox(height: 4),
            Text(
              action.label,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final actions = _ContainerAction.forRow(row);
    final width = actions.length * buttonWidth;
    final enabled = actions.isNotEmpty && widget.onAction != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TapRegion(
        onTapOutside: (_) {
          if (!reveal.isDismissed) close();
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: GestureDetector(
            onHorizontalDragStart: enabled ? (_) => reveal.stop() : null,
            onHorizontalDragUpdate: enabled
                ? (d) => reveal.value -= d.delta.dx / width
                : null,
            onHorizontalDragEnd: enabled
                ? (d) {
                    final dx = d.velocity.pixelsPerSecond.dx;
                    if (dx < -350 || (dx < 350 && reveal.value >= .4)) {
                      reveal.forward();
                    } else {
                      close();
                    }
                  }
                : null,
            onHorizontalDragCancel: enabled ? close : null,
            child: AnimatedBuilder(
              animation: reveal,
              builder: (context, child) => Stack(
                children: [
                  if (!reveal.isDismissed)
                    Positioned.fill(
                      child: IgnorePointer(
                        ignoring: !reveal.isCompleted || !enabled,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: actions.map(button).toList(),
                        ),
                      ),
                    ),
                  Transform.translate(
                    offset: Offset(-reveal.value * width, 0),
                    child: GestureDetector(
                      onTap: reveal.isDismissed ? null : close,
                      child: child,
                    ),
                  ),
                ],
              ),
              child: Material(
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 10, 12, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text("${row['Names']}", style: heading),
                          ),
                          if (widget.pending)
                            const Padding(
                              padding: EdgeInsets.all(12),
                              child: SizedBox.square(
                                dimension: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                            )
                          else if (actions.isNotEmpty)
                            IconButton(
                              tooltip: '容器操作',
                              icon: const Icon(Icons.more_horiz),
                              onPressed: enabled
                                  ? () {
                                      if (reveal.isDismissed) {
                                        reveal.forward();
                                      } else {
                                        close();
                                      }
                                    }
                                  : null,
                            ),
                        ],
                      ),
                      Text(
                        "${row['Image']}",
                        style: const TextStyle(color: Colors.blueGrey),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 10,
                        children: [
                          Text(
                            "${row['State']}",
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: row['State'] == 'running'
                                  ? green
                                  : const Color(0xffb45309),
                            ),
                          ),
                          Text("${row['Status']}"),
                        ],
                      ),
                      if ((row['Ports'] ?? '') != '') Text("${row['Ports']}"),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
