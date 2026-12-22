part of 'main.dart';

// Desktop panels share the Finder sidebar palette and compact controls.
ThemeData _macPanelTheme(ThemeData theme) {
  final dark = theme.brightness == Brightness.dark;
  final colors = theme.colorScheme.copyWith(
    primary: dark ? const Color(0xff409cff) : const Color(0xff007aff),
    onPrimary: Colors.white,
    surface: dark ? const Color(0xff242427) : Colors.white,
    onSurface: dark ? const Color(0xfff5f5f7) : const Color(0xff1d1d1f),
    onSurfaceVariant: dark ? const Color(0xffb1b1b8) : const Color(0xff696970),
    surfaceContainerLow: dark
        ? const Color(0xff303034)
        : const Color(0xfff6f6f8),
    surfaceContainer: dark ? const Color(0xff29292c) : const Color(0xffededf0),
    outlineVariant: dark ? Colors.white12 : const Color(0xffe5e5e8),
  );
  final text = theme.textTheme.apply(
    bodyColor: colors.onSurface,
    displayColor: colors.onSurface,
  );
  return theme.copyWith(
    colorScheme: colors,
    dividerColor: colors.outlineVariant,
    cardTheme: theme.cardTheme.copyWith(color: colors.surfaceContainerLow),
    popupMenuTheme: macPopupMenuTheme(theme),
    splashFactory: NoSplash.splashFactory,
    textTheme: text.copyWith(
      bodyMedium: text.bodyMedium?.copyWith(
        fontSize: 14,
        letterSpacing: 0,
        height: 1.5,
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        foregroundColor: colors.onSurfaceVariant,
        fixedSize: const Size.square(30),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
  );
}

/// The desktop frame already clips its content. Standalone pages need their
/// own rounded corners.
class _MacPanelBody extends StatelessWidget {
  const _MacPanelBody({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final framed =
        context.getInheritedWidgetOfExactType<_DesktopWindowTitleScope>() !=
        null;
    final theme = _macPanelTheme(Theme.of(context));
    return Theme(
      data: theme,
      child: Material(
        color: theme.colorScheme.surface,
        borderRadius: framed ? BorderRadius.zero : BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }
}

class _MacPanelSearch extends StatelessWidget {
  const _MacPanelSearch({
    required this.controller,
    required this.hint,
    required this.onChanged,
  });
  final TextEditingController controller;
  final String hint;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(7),
      borderSide: BorderSide.none,
    );
    return TextField(
      controller: controller,
      onChanged: (_) => onChanged(),
      style: const TextStyle(fontSize: 12, letterSpacing: 0),
      decoration: InputDecoration(
        filled: true,
        fillColor: colors.onSurface.withValues(alpha: .065),
        border: border,
        focusedBorder: border.copyWith(
          borderSide: BorderSide(color: colors.primary),
        ),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(vertical: 7),
        hintText: _ui(context, hint),
        hintStyle: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
        prefixIcon: Icon(
          Icons.search_rounded,
          size: 17,
          color: colors.onSurfaceVariant,
        ),
        prefixIconConstraints: const BoxConstraints.tightFor(
          width: 29,
          height: 28,
        ),
        suffixIconConstraints: const BoxConstraints.tightFor(
          width: 26,
          height: 28,
        ),
        suffixIcon: controller.text.isEmpty
            ? null
            : IconButton(
                tooltip: _ui(context, '清除搜索'),
                onPressed: () {
                  controller.clear();
                  onChanged();
                },
                icon: const Icon(Icons.cancel_rounded, size: 15),
              ),
      ),
    );
  }
}

class _MacPanelAction extends StatelessWidget {
  const _MacPanelAction(
    this.label,
    this.icon, {
    required this.onPressed,
    this.iconOnly = false,
    this.primary = false,
  });
  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool iconOnly, primary;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tooltip = _ui(context, label);
    if (iconOnly) {
      return IconButton(
        tooltip: tooltip,
        onPressed: onPressed,
        icon: Icon(icon, size: 18),
        style: primary
            ? IconButton.styleFrom(
                backgroundColor: _settingsBlue,
                foregroundColor: Colors.white,
              )
            : null,
      );
    }
    return Tooltip(
      message: tooltip,
      child: TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: primary ? Colors.white : colors.onSurface,
          backgroundColor: primary ? _settingsBlue : null,
          disabledBackgroundColor: primary
              ? colors.onSurface.withValues(alpha: .08)
              : null,
          minimumSize: const Size(0, 28),
          visualDensity: VisualDensity.standard,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          textStyle: theme.textTheme.labelMedium?.copyWith(
            fontSize: 12,
            letterSpacing: 0,
          ),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
        ),
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        label: Text(tooltip),
      ),
    );
  }
}

/// Shared desktop chrome. Keep the controls above the drag target so a click
/// takes effect immediately, without waiting for the double-click timeout.
class _MacWindowFrame extends StatelessWidget {
  const _MacWindowFrame({
    super.key,
    this.titleKey,
    required this.title,
    required this.child,
    required this.onClose,
    this.onMinimize,
    this.onZoom,
    this.zoomed = false,
    this.restoreLabel,
    this.onMoveStart,
    this.onMove,
    this.trailing,
    this.leadingAccessory,
    this.titleInset = 80,
    this.unifiedToolbar = false,
    this.background,
    this.borderOnForeground = true,
    this.dark,
    this.active = true,
  });

  final Key? titleKey;
  final Widget title, child;
  final VoidCallback onClose;
  final VoidCallback? onMinimize, onZoom, onMoveStart;
  final ValueChanged<Offset>? onMove;
  final bool zoomed, active;
  final String? restoreLabel;
  final Widget? trailing, leadingAccessory;
  final double titleInset;
  final bool unifiedToolbar;
  final Color? background;
  final bool borderOnForeground;
  final bool? dark;

  static const _radius = BorderRadius.all(Radius.circular(12));

  @override
  Widget build(BuildContext context) {
    final night = dark ?? Theme.of(context).brightness == Brightness.dark;
    final dragArea = GestureDetector(
      key: unifiedToolbar ? titleKey : null,
      behavior: HitTestBehavior.opaque,
      // A quick drag can arrive as one move while double-tap is pending.
      dragStartBehavior: DragStartBehavior.down,
      onDoubleTap: onZoom,
      onPanStart: onMoveStart == null ? null : (_) => onMoveStart!(),
      onPanUpdate: onMove == null ? null : (event) => onMove!(event.delta),
    );
    final controls = _TrafficLights(
      dots: [
        _TrafficDot(
          label: _ui(context, '关闭'),
          color: const Color(0xfff55b57),
          glyph: '×',
          action: onClose,
        ),
        _TrafficDot(
          label: _ui(context, '最小化'),
          color: const Color(0xfffabc2e),
          glyph: '−',
          action: onMinimize,
        ),
        _TrafficDot(
          label: _ui(context, zoomed ? restoreLabel ?? '还原窗口' : '最大化'),
          color: const Color(0xff30c942),
          glyph: '+',
          action: onZoom,
        ),
      ],
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: _radius,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: active ? .21 : .12),
            blurRadius: active ? 32 : 16,
            offset: Offset(0, active ? 12 : 6),
          ),
        ],
      ),
      child: Material(
        color: background ?? (night ? const Color(0xff242427) : Colors.white),
        borderOnForeground: borderOnForeground,
        shape: RoundedRectangleBorder(
          borderRadius: _radius,
          side: BorderSide(color: night ? Colors.white24 : Colors.white),
        ),
        clipBehavior: Clip.antiAlias,
        child: unifiedToolbar
            ? _MacWindowToolbar(
                controls: controls,
                dragArea: dragArea,
                trailing: trailing,
                child: child,
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    key: titleKey,
                    height: 44,
                    color: night
                        ? const Color(0xff303034)
                        : const Color(0xffefefef),
                    foregroundDecoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          color: night
                              ? Colors.white12
                              : const Color(0xffdfdfe1),
                        ),
                      ),
                    ),
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: titleInset),
                          child: DefaultTextStyle.merge(
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.2,
                              letterSpacing: 0,
                              fontWeight: FontWeight.w600,
                              color: night
                                  ? const Color(0xffdedee2)
                                  : const Color(0xff58585f),
                            ),
                            child: title,
                          ),
                        ),
                        Positioned.fill(child: dragArea),
                        Positioned(
                          left: 12,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [controls, ?leadingAccessory],
                          ),
                        ),
                        if (trailing != null)
                          Positioned(right: 8, child: trailing!),
                      ],
                    ),
                  ),
                  Flexible(child: child),
                ],
              ),
      ),
    );
  }
}

/// Lets a panel put its own toolbar in the title bar while the frame keeps
/// ownership of movement, zoom, window controls and their shortcuts.
class _MacWindowToolbar extends InheritedWidget {
  const _MacWindowToolbar({
    required this.controls,
    required this.dragArea,
    required this.trailing,
    required super.child,
  });

  final Widget controls, dragArea;
  final Widget? trailing;

  @override
  bool updateShouldNotify(_MacWindowToolbar oldWidget) =>
      controls != oldWidget.controls ||
      dragArea != oldWidget.dragArea ||
      trailing != oldWidget.trailing;
}

/// Settings and About are single-instance panels. Opening them again restores
/// their contents from app preferences without creating a new desktop task.
class _MacPanelWindow extends StatefulWidget {
  const _MacPanelWindow({
    required this.title,
    required this.size,
    required this.child,
    this.frameKey,
    this.trailing,
  });
  final String title;
  final Size size;
  final Widget child;
  final Key? frameKey;
  final Widget? trailing;

  @override
  State<_MacPanelWindow> createState() => _MacPanelWindowState();
}

class _MacPanelWindowState extends State<_MacPanelWindow> {
  bool zoomed = false;
  Offset offset = Offset.zero;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, c) {
      final inset = zoomed ? 16.0 : 24.0;
      final available = Size(
        max(0, c.maxWidth - inset),
        max(0, c.maxHeight - inset),
      );
      final size = zoomed
          ? available
          : BoxConstraints.loose(available).constrain(widget.size);
      final dx = max(0.0, (c.maxWidth - size.width) / 2 - 8);
      final dy = max(0.0, (c.maxHeight - size.height) / 2 - 8);
      Offset constrain(Offset value) =>
          Offset(value.dx.clamp(-dx, dx), value.dy.clamp(-dy, dy));
      void close() => Navigator.of(context).maybePop();
      return Center(
        child: Transform.translate(
          offset: constrain(offset),
          child: SizedBox.fromSize(
            size: size,
            child: _MacWindowFrame(
              key: widget.frameKey,
              title: Text(widget.title),
              trailing: widget.trailing,
              onClose: close,
              onMinimize: close,
              zoomed: zoomed,
              onZoom: () => setState(() {
                zoomed = !zoomed;
                offset = Offset.zero;
              }),
              onMove: (delta) =>
                  setState(() => offset = constrain(offset + delta)),
              child: widget.child,
            ),
          ),
        ),
      );
    },
  );
}

/// 一个交通灯按钮的外观与行为。
class _TrafficDot {
  const _TrafficDot({
    required this.label,
    required this.color,
    required this.glyph,
    required this.action,
  });

  final String label;
  final Color color;
  final String glyph;
  final VoidCallback? action;
}

/// 窗口左上角的三个交通灯按钮。
///
/// 只在鼠标进入这一组时显示 × − +，移开就隐藏，和 macOS 的观感一致。
class _TrafficLights extends StatefulWidget {
  const _TrafficLights({required this.dots});
  final List<_TrafficDot> dots;
  @override
  State<_TrafficLights> createState() => _TrafficLightsState();
}

class _TrafficLightsState extends State<_TrafficLights> {
  bool hovering = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => hovering = true),
    onExit: (_) => setState(() => hovering = false),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final dot in widget.dots)
          Tooltip(
            message: dot.label,
            child: InkResponse(
              onTap: dot.action,
              radius: 14,
              child: SizedBox(
                width: 20,
                height: 30,
                child: Center(
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: dot.action == null
                          ? Theme.of(context).disabledColor
                          : dot.color,
                      border: Border.all(color: const Color(0x16000000)),
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: hovering && dot.action != null
                        ? Text(
                            dot.glyph,
                            textScaler: TextScaler.noScaling,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1,
                              fontWeight: FontWeight.w700,
                              color: Colors.black.withValues(alpha: .55),
                            ),
                          )
                        : null,
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}
