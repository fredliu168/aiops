part of 'main.dart';

/// Modal confirmations share the window style, without desktop resize actions.
class MacDialog extends StatelessWidget {
  const MacDialog({
    super.key,
    this.title,
    this.content,
    this.actions = const <Widget>[],
    this.width = 460,
  });

  final Widget? title;
  final Widget? content;
  final List<Widget> actions;
  final double width;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: width),
        child: _MacWindowFrame(
          title: title ?? const SizedBox.shrink(),
          onClose: () => Navigator.of(context).maybePop(),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (content != null)
                  Flexible(
                    child: DefaultTextStyle.merge(
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.45,
                        color: dark
                            ? const Color(0xFFC7C7CC)
                            : const Color(0xFF3A3A3C),
                      ),
                      // 内容比窗口高时整块滚动，避免溢出。
                      child: SingleChildScrollView(child: content!),
                    ),
                  ),
                if (actions.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final action in actions)
                        _MacDialogAction(child: action),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 把对话框里的按钮压成 macOS 尺寸（默认 13pt、32 高、圆角 6）。
class _MacDialogAction extends StatelessWidget {
  const _MacDialogAction({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 30),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
            textStyle: theme.textTheme.labelLarge?.copyWith(
              letterSpacing: 0,
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 30),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
            textStyle: theme.textTheme.labelLarge?.copyWith(
              letterSpacing: 0,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
      child: child,
    );
  }
}

/// 统一的弹窗入口：浅遮罩 + 系统观感。
///
/// 参数和 `showDialog` 一致，项目里原来的 `showDialog(...)` 直接换名字即可。
Future<T?> showMacDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
}) => showDialog<T>(
  context: context,
  barrierDismissible: barrierDismissible,
  barrierColor: barrierColor ?? Colors.black.withValues(alpha: .22),
  builder: builder,
);
