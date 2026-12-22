part of 'main.dart';

class DesktopNetworkSpeed extends StatelessWidget {
  const DesktopNetworkSpeed(
    this.traffic, {
    super.key,
    this.compact = false,
    this.onDark = false,
  });

  final DesktopTraffic traffic;
  final bool compact, onDark;

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    final colors = Theme.of(context).colorScheme;
    final dark = onDark || Theme.of(context).brightness == Brightness.dark;
    final style = TextStyle(
      color: onDark ? Colors.white : colors.onSurface,
      fontSize: compact ? 10.5 : 11.5,
      height: 1.15,
      letterSpacing: 0,
      fontWeight: FontWeight.w500,
      fontFeatures: const [ui.FontFeature.tabularFigures()],
    );
    Widget rate(bool down, String label) => SizedBox(
      width: 82,
      height: 16,
      child: Row(
        children: [
          Icon(
            down ? Icons.arrow_downward_rounded : Icons.arrow_upward_rounded,
            size: 14,
            color: down
                ? (dark ? const Color(0xff64b5ff) : const Color(0xff0068cf))
                : (dark ? const Color(0xff5cdda2) : const Color(0xff087e52)),
          ),
          const SizedBox(width: 2),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(label, style: style),
            ),
          ),
        ],
      ),
    );

    return ValueListenableBuilder(
      valueListenable: traffic,
      builder: (_, speed, _) {
        final down = formatRate(speed.down);
        final up = formatRate(speed.up);
        final description = en
            ? 'Remote desktop · Download $down · Upload $up'
            : '远程桌面 · 下载 $down · 上传 $up';
        return Tooltip(
          message: description,
          child: Semantics(
            label: description,
            excludeSemantics: true,
            child: Flex(
              mainAxisSize: MainAxisSize.min,
              direction: compact ? Axis.vertical : Axis.horizontal,
              children: [rate(true, down), rate(false, up)],
            ),
          ),
        );
      },
    );
  }
}

Widget _desktopControls(
  RemoteDesktopSession session, {
  required bool full,
  required VoidCallback toggle,
  required VoidCallback exit,
  bool onDark = false,
}) => DesktopControls(
  settings: session.protocol.native ? session._settings : null,
  onApply: session.changeNativeSettings,
  onPaste: session.native?.textPaste == true
      ? () => session.native?.pasteText()
      : null,
  onFiles: session.native?.fileClipboard == true
      ? (upload) => session.native?.transferFiles(upload: upload)
      : null,
  fullscreen: full,
  onToggle: toggle,
  onExit: exit,
  onDark: onDark,
);

class DesktopControls extends StatelessWidget {
  const DesktopControls({
    super.key,
    required this.settings,
    required this.onApply,
    required this.fullscreen,
    required this.onToggle,
    required this.onExit,
    this.onPaste,
    this.onFiles,
    this.onDark = false,
  });
  final ValueChanged<bool>? onFiles;
  final VoidCallback? onPaste;
  final NativeDesktopSettings? settings;
  final Future<void> Function(NativeDesktopSettings) onApply;
  final bool fullscreen, onDark;
  final VoidCallback onToggle, onExit;

  Future<void> _show(BuildContext context, bool en) async {
    final box = context.findRenderObject() as RenderBox;
    final anchor = box.localToGlobal(box.size.bottomRight(Offset.zero));
    final initial = settings;
    var resolution = _nativeDesktopResolutions.indexWhere(
      (r) => r.width == initial?.width && r.height == initial?.height,
    );
    var fps = initial?.fps;
    var busy = false;
    String? page;
    String? error;
    // Keep the menu on the root navigator when the full-screen bar auto-hides.
    final action = await showDialog<VoidCallback>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final size = MediaQuery.sizeOf(ctx);
          final width = min(en ? 238.0 : 212.0, max(1.0, size.width - 16));
          final top = min(anchor.dy + 4, max(8.0, size.height - 280));
          final left = (anchor.dx - width)
              .clamp(8.0, max(8.0, size.width - width - 8))
              .toDouble();
          const subWidth = 218.0;
          final right = left + width + subWidth <= size.width - 8;
          final compact = !right && left < subWidth + 8;
          final preset = resolution < 0
              ? null
              : _nativeDesktopResolutions[resolution];
          final selected = preset == null || fps == null
              ? null
              : NativeDesktopSettings(
                  width: preset.width,
                  height: preset.height,
                  fps: fps!,
                );
          final theme = Theme.of(ctx);
          final dark = theme.brightness == Brightness.dark;
          final ink = dark ? Colors.white : const Color(0xff202124);
          final divider = Divider(
            height: 9,
            thickness: .5,
            indent: 8,
            endIndent: 8,
            color: ink.withValues(alpha: .19),
          );
          void show(String? value) {
            if (!busy && page != value) update(() => page = value);
          }

          Widget row(
            IconData? icon,
            String title,
            VoidCallback tap, {
            String? branch,
            String? detail,
            bool checked = false,
            bool destructive = false,
          }) {
            final active = branch != null && page == branch;
            final color = active
                ? Colors.white
                : destructive
                ? (dark ? const Color(0xffff6961) : const Color(0xffd82920))
                : ink;
            return MouseRegion(
              onEnter: compact || (icon == null) ? null : (_) => show(branch),
              child: TextButton(
                key: branch == null ? null : ValueKey(branch),
                onPressed: busy ? null : tap,
                style:
                    TextButton.styleFrom(
                      backgroundColor: active
                          ? const Color(0xff3679f6)
                          : Colors.transparent,
                      foregroundColor: color,
                      minimumSize: const Size(0, 27),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 4,
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                      ),
                      textStyle: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w400,
                      ),
                    ).copyWith(
                      overlayColor: WidgetStateProperty.resolveWith(
                        (states) =>
                            states.contains(WidgetState.hovered) ||
                                states.contains(WidgetState.focused)
                            ? const Color(0xff3679f6)
                            : null,
                      ),
                      foregroundColor: WidgetStateProperty.resolveWith(
                        (states) =>
                            states.contains(WidgetState.hovered) ||
                                states.contains(WidgetState.focused)
                            ? Colors.white
                            : color,
                      ),
                    ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 17,
                      child: Icon(
                        checked ? Icons.check : icon,
                        size: 16,
                        color: null,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(title, overflow: TextOverflow.ellipsis),
                    ),
                    if (detail != null)
                      Opacity(
                        opacity: .75,
                        child: Text(
                          detail,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    if (branch != null)
                      const Icon(Icons.chevron_right, size: 16),
                  ],
                ),
              ),
            );
          }

          Widget panel(
            double x,
            double y,
            double w,
            List<Widget> items,
          ) => Positioned(
            left: x,
            top: y,
            width: w,
            child: Container(
              constraints: BoxConstraints(
                maxHeight: max(0.0, size.height - y - 8),
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x33000000),
                    blurRadius: 22,
                    offset: Offset(0, 7),
                  ),
                  BoxShadow(color: Color(0x26000000), blurRadius: 2),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
                  child: Container(
                    decoration: BoxDecoration(
                      color:
                          (dark
                                  ? const Color(0xff29292d)
                                  : const Color(0xfff6f6fa))
                              .withValues(alpha: .79),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: dark ? .18 : .6),
                        width: .6,
                      ),
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      child: SingleChildScrollView(
                        key: ValueKey(x == left && !compact ? 'main' : page),
                        padding: const EdgeInsets.all(5),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: items,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          const res = 'desktop-resolution',
              rate = 'desktop-framerate',
              files = 'desktop-files';
          final subTop = min(
            top +
                (page == rate
                    ? 27.0
                    : page == files && initial != null
                    ? 90.0
                    : 0.0),
            max(8.0, size.height - 288),
          );
          return Stack(
            children: [
              if (!compact || page == null)
                panel(left, top, width, [
                  if (initial != null) ...[
                    row(
                      Icons.desktop_mac_outlined,
                      en ? 'Resolution' : '分辨率',
                      () => show(res),
                      branch: res,
                      detail: preset == null
                          ? null
                          : preset.width == 0
                          ? (en ? 'Native' : '原始')
                          : preset.height == 0
                          ? '${preset.width} px'
                          : '${preset.width} × ${preset.height}',
                    ),
                    row(
                      Icons.speed,
                      en ? 'Frame rate' : '帧率',
                      () => show(rate),
                      branch: rate,
                      detail: '$fps FPS',
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.all(6),
                        child: Text(
                          error!,
                          style: TextStyle(
                            color: theme.colorScheme.error,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                      onPressed: busy || selected == null || selected == initial
                          ? null
                          : () async {
                              update(() {
                                busy = true;
                                error = null;
                                page = null;
                              });
                              try {
                                await onApply(selected);
                                if (ctx.mounted &&
                                    ModalRoute.of(ctx)?.isCurrent == true) {
                                  Navigator.pop(ctx);
                                }
                              } catch (e) {
                                if (ctx.mounted) {
                                  update(() {
                                    busy = false;
                                    error = e.toString().replaceFirst(
                                      'Bad state: ',
                                      '',
                                    );
                                  });
                                }
                              }
                            },
                      child: Text(
                        busy
                            ? (en ? 'Reconnecting…' : '正在重新连接…')
                            : (en ? 'Apply' : '应用'),
                      ),
                    ),
                    divider,
                  ],
                  if (onPaste != null) ...[
                    row(
                      Icons.content_paste_rounded,
                      en ? 'Paste local text' : '粘贴本机文字',
                      () => Navigator.pop<VoidCallback>(ctx, onPaste),
                    ),
                    divider,
                  ],
                  if (onFiles != null) ...[
                    row(
                      Icons.folder_open_outlined,
                      en ? 'File transfer' : '文件传输',
                      () => show(files),
                      branch: files,
                    ),
                    divider,
                  ],
                  row(
                    fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                    fullscreen
                        ? (en ? 'Exit full screen' : '退出全屏')
                        : (en ? 'Enter full screen' : '进入全屏'),
                    () => Navigator.pop(ctx, onToggle),
                  ),
                  divider,
                  row(
                    Icons.logout_rounded,
                    en ? 'End session' : '退出控制',
                    () => Navigator.pop(ctx, onExit),
                    destructive: true,
                  ),
                ]),
              if (page != null)
                panel(
                  compact
                      ? left
                      : right
                      ? left + width - 1
                      : left - subWidth + 1,
                  compact ? top : subTop,
                  compact ? width : subWidth,
                  [
                    if (compact) ...[
                      row(
                        Icons.chevron_left,
                        en ? 'Back' : '返回',
                        () => show(null),
                      ),
                      divider,
                    ],
                    if (page == res)
                      for (final (i, r) in _nativeDesktopResolutions.indexed)
                        row(
                          null,
                          _resolutionLabel(r, en),
                          () => update(() {
                            resolution = i;
                            page = null;
                          }),
                          checked: i == resolution,
                        ),
                    if (page == rate)
                      for (final value in _nativeDesktopFpsOptions.reversed)
                        row(
                          null,
                          '$value FPS',
                          () => update(() {
                            fps = value;
                            page = null;
                          }),
                          checked: value == fps,
                        ),
                    if (page == files) ...[
                      row(
                        null,
                        en ? 'Copy remote files here' : '复制远端文件到本机',
                        () => Navigator.pop<VoidCallback>(
                          ctx,
                          () => onFiles!(false),
                        ),
                      ),
                      row(
                        null,
                        en ? 'Paste local files remotely' : '粘贴本机文件到远端',
                        () => Navigator.pop<VoidCallback>(
                          ctx,
                          () => onFiles!(true),
                        ),
                      ),
                    ],
                  ],
                ),
            ],
          );
        },
      ),
    );
    action?.call();
  }

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: onDark
            ? Colors.white
            : Theme.of(context).colorScheme.onSurface,
        backgroundColor:
            (onDark ? Colors.white : Theme.of(context).colorScheme.onSurface)
                .withValues(alpha: .08),
        padding: const EdgeInsets.symmetric(horizontal: 9),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
      ),
      onPressed: () => _show(context, en),
      icon: const Icon(Icons.tune_rounded, size: 17),
      label: Text(
        en ? 'Controls' : '控制中心',
        style: const TextStyle(fontSize: 13),
      ),
    );
  }
}
