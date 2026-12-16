part of 'main.dart';

/// macOS 风格的弹出菜单：圆角面板 + 背景模糊 + 细描边 + 阴影，
/// 悬停时整行高亮成强调色（和系统菜单一致）。
///
/// 项目里原来用 `PopupMenuButton` / `showMenu`，行高 48、白底直角，和桌面
/// 风格不搭；这里统一换成系统观感，调用方只需要提供条目。
class MacMenuEntry<T> {
  const MacMenuEntry.item(
    this.label, {
    this.value,
    this.icon,
    this.enabled = true,
    this.checked = false,
    this.onSelected,
  }) : divider = false;

  const MacMenuEntry.divider()
    : label = '',
      value = null,
      icon = null,
      enabled = false,
      checked = false,
      onSelected = null,
      divider = true;

  final String label;
  final T? value;
  final IconData? icon;
  final bool enabled;

  /// 勾选状态，用于「当前视图」「显示隐藏项」这类开关。
  final bool checked;
  final VoidCallback? onSelected;
  final bool divider;
}

/// 将菜单的 [anchor] 对齐到全局坐标 [position]，返回用户选中的值。
Future<T?> showMacMenu<T>({
  required BuildContext context,
  required Offset position,
  required List<MacMenuEntry<T>> entries,
  Alignment anchor = Alignment.topLeft,
  double minWidth = 0,
}) async {
  if (entries.isEmpty) return null;
  final overlay =
      Overlay.of(context, rootOverlay: true).context.findRenderObject()
          as RenderBox;
  final screen = overlay.size;
  // 菜单宽度按最长条目估算，再夹到合理范围。
  var width = minWidth;
  for (final entry in entries) {
    if (entry.divider) continue;
    var units = 0;
    for (final rune in entry.label.runes) {
      units += rune > 0x2e80 ? 2 : 1;
    }
    final candidate = units * 7.4 + (entry.checked ? 46 : 30);
    if (candidate > width) width = candidate;
  }
  width = width.clamp(150.0, 300.0);
  final height =
      entries.fold<double>(0, (sum, e) => sum + (e.divider ? 9 : 28)) + 10;
  final origin = position - anchor.alongSize(Size(width, height));
  final left = origin.dx
      .clamp(4.0, max(4.0, screen.width - width - 4))
      .toDouble();
  final top = origin.dy
      .clamp(4.0, max(4.0, screen.height - height - 4))
      .toDouble();
  return showDialog<T>(
    context: context,
    barrierColor: Colors.transparent,
    barrierDismissible: true,
    builder: (_) =>
        _MacMenuRoute<T>(left: left, top: top, width: width, entries: entries),
  );
}

class _MacMenuRoute<T> extends StatelessWidget {
  const _MacMenuRoute({
    required this.left,
    required this.top,
    required this.width,
    required this.entries,
  });

  final double left, top, width;
  final List<MacMenuEntry<T>> entries;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final panel = dark ? const Color(0xFF2C2C2E) : const Color(0xFFF5F5F7);
    final border = dark
        ? Colors.white.withValues(alpha: .12)
        : Colors.black.withValues(alpha: .08);
    return Stack(
      children: [
        Positioned(
          left: left,
          top: top,
          width: width,
          child: Material(
            type: MaterialType.transparency,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                child: Container(
                  decoration: BoxDecoration(
                    color: panel.withValues(alpha: .88),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: border),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: .22),
                        blurRadius: 24,
                        offset: const Offset(0, 10),
                      ),
                    ],
                  ),
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final entry in entries)
                        if (entry.divider)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            child: Container(
                              height: 1,
                              color: dark
                                  ? Colors.white.withValues(alpha: .12)
                                  : Colors.black.withValues(alpha: .08),
                            ),
                          )
                        else
                          _MacMenuItem<T>(entry: entry),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _MacMenuItem<T> extends StatefulWidget {
  const _MacMenuItem({required this.entry});
  final MacMenuEntry<T> entry;
  @override
  State<_MacMenuItem<T>> createState() => _MacMenuItemState<T>();
}

class _MacMenuItemState<T> extends State<_MacMenuItem<T>> {
  bool hovering = false;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final entry = widget.entry;
    final enabled = entry.enabled;
    final foreground = !enabled
        ? (dark ? const Color(0xFF6E6E73) : const Color(0xFFB0B0B6))
        : hovering
        ? Colors.white
        : (dark ? const Color(0xFFE8EAED) : const Color(0xFF1D1D1F));
    return MouseRegion(
      onEnter: (_) => setState(() => hovering = true),
      onExit: (_) => setState(() => hovering = false),
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled
            ? () {
                Navigator.of(context).pop(entry.value);
                entry.onSelected?.call();
              }
            : null,
        child: Container(
          height: 28,
          margin: const EdgeInsets.symmetric(horizontal: 5),
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: hovering && enabled ? brandBlue : null,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 18,
                child: entry.checked
                    ? Icon(Icons.check, size: 13, color: foreground)
                    : entry.icon == null
                    ? null
                    : Icon(entry.icon, size: 13, color: foreground),
              ),
              Expanded(
                child: Text(
                  _ui(context, entry.label),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, color: foreground),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 直接挂在按钮上的 macOS 风格菜单，用起来像 [PopupMenuButton]。
class MacMenuButton<T> extends StatefulWidget {
  const MacMenuButton({
    super.key,
    required this.child,
    required this.entries,
    this.tooltip,
    this.onSelected,
    this.enabled = true,
  });

  final Widget child;
  final List<MacMenuEntry<T>> Function() entries;
  final ValueChanged<T>? onSelected;
  final String? tooltip;
  final bool enabled;

  @override
  State<MacMenuButton<T>> createState() => _MacMenuButtonState<T>();
}

class _MacMenuButtonState<T> extends State<MacMenuButton<T>> {
  final key = GlobalKey();

  Future<void> open() async {
    if (!widget.enabled) return;
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final origin = box.localToGlobal(Offset.zero);
    final value = await showMacMenu<T>(
      context: context,
      position: origin + Offset(0, box.size.height + 4),
      entries: widget.entries(),
    );
    if (value != null) widget.onSelected?.call(value);
  }

  @override
  Widget build(BuildContext context) {
    final child = GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onTap: open,
      child: widget.child,
    );
    if (widget.tooltip == null) return child;
    return Tooltip(message: widget.tooltip!, child: child);
  }
}

/// 让普通 `PopupMenuButton` 的弹出层也接近 macOS 观感（圆角、无边缘光晕）。
PopupMenuThemeData macPopupMenuTheme(ThemeData theme) => PopupMenuThemeData(
  color: theme.brightness == Brightness.dark
      ? const Color(0xFF2C2C2E)
      : const Color(0xFFF5F5F7),
  surfaceTintColor: Colors.transparent,
  elevation: 16,
  shadowColor: Colors.black.withValues(alpha: .28),
  shape: RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(10),
    side: BorderSide(
      color: theme.brightness == Brightness.dark
          ? Colors.white.withValues(alpha: .12)
          : Colors.black.withValues(alpha: .08),
    ),
  ),
  textStyle: const TextStyle(fontSize: 13),
);
