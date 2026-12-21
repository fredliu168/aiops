part of 'main.dart';

// 同一应用的多扇窗口共享同一个落点，文件浮窗用各自的 OverlayEntry 定位。
final _dockTargets = <String, GlobalKey>{
  for (final app in _DesktopLayout._apps) app.section: GlobalKey(),
  'calendar': GlobalKey(),
  'remote-desktop': GlobalKey(),
};

/// 只变换绘制结果，保留窗口布局、滚动位置和编辑状态。收起完成后才停止绘制。
class _WindowMinimize extends StatefulWidget {
  const _WindowMinimize({
    required this.minimized,
    required this.target,
    required this.child,
  });

  final bool minimized;
  final GlobalKey target;
  final Widget child;

  @override
  State<_WindowMinimize> createState() => _WindowMinimizeState();
}

class _WindowMinimizeState extends State<_WindowMinimize>
    with SingleTickerProviderStateMixin {
  late final animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
    reverseDuration: const Duration(milliseconds: 240),
    value: widget.minimized ? 1 : 0,
  );
  Offset? pivot;

  @override
  void didUpdateWidget(_WindowMinimize oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.minimized == oldWidget.minimized) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      animation.value = widget.minimized ? 1 : 0;
      return;
    }
    // 拖动排序、移动窗口或切换屏幕后，按本次布局重新定位。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      final icon =
          widget.target.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return;
      final screen = MediaQuery.sizeOf(context);
      final center = icon != null && icon.hasSize
          ? icon.localToGlobal(icon.size.center(Offset.zero))
          : Offset(screen.width / 2, screen.height);
      // 横向滚动后，屏幕外的图标取最近的边缘。
      pivot = box.globalToLocal(
        Offset(center.dx.clamp(0.0, screen.width), center.dy),
      );
    });
    if (widget.minimized) {
      animation.forward();
    } else {
      animation.reverse();
    }
  }

  @override
  void dispose() {
    animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: animation,
    child: RepaintBoundary(child: widget.child),
    builder: (context, child) {
      final t = Curves.easeInOutCubic.transform(animation.value);
      return Offstage(
        offstage: animation.isCompleted,
        child: IgnorePointer(
          ignoring: widget.minimized,
          child: Transform.scale(
            alignment: Alignment.topLeft,
            origin: pivot,
            scale: 1 - .98 * t,
            child: Opacity(
              opacity: (1 - t * t * t).clamp(0.0, 1.0),
              child: child,
            ),
          ),
        ),
      );
    },
  );
}
