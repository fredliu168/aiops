part of 'main.dart';

/// macOS 风格的对话框与弹窗外壳。
///
/// 系统弹窗的观感是：圆角面板 + 背景模糊 + 细描边 + 柔和投影，遮罩很浅，
/// 标题 13pt 加粗，按钮在右下角排成一行。这里的 [MacDialog] 用法和
/// `AlertDialog` 基本一致（title / content / actions），方便整项目替换。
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
    final panel = dark ? const Color(0xFF2C2C2E) : const Color(0xFFF7F7F9);
    // 用 Dialog 提供 Material / 焦点作用域，但背景透明，自己画面板。
    return Dialog(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.all(28),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: min(width, MediaQuery.sizeOf(context).width - 80),
          maxHeight: MediaQuery.sizeOf(context).height - 110,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(sigmaX: 30, sigmaY: 30),
            child: Container(
              decoration: BoxDecoration(
                color: panel.withValues(alpha: .92),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: dark
                      ? Colors.white.withValues(alpha: .14)
                      : Colors.black.withValues(alpha: .08),
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: .26),
                    blurRadius: 40,
                    offset: const Offset(0, 16),
                  ),
                ],
              ),
              // 面板自带底色，内容要放在透明的 Material 里，
              // 否则 ListTile 的 ink 会被这层装饰挡住。
              child: Material(
                type: MaterialType.transparency,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (title != null)
                        DefaultTextStyle.merge(
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: dark ? const Color(0xFFF2F2F7) : ink,
                          ),
                          child: title!,
                        ),
                      if (title != null && content != null)
                        const SizedBox(height: 10),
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
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            for (final action in actions)
                              Padding(
                                padding: const EdgeInsets.only(left: 8),
                                child: _MacDialogAction(child: action),
                              ),
                          ],
                        ),
                      ],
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
            textStyle: const TextStyle(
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
            textStyle: const TextStyle(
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
