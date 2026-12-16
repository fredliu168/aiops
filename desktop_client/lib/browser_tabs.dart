part of 'main.dart';

/// Flutter owns the chrome. WebKit keeps the actual page and its history.
class _BrowserTab {
  _BrowserTab(this.id);

  final int id;
  final address = TextEditingController();
  final search = TextEditingController();
  final anchor = GlobalKey();
  String title = '';
  String hoverUrl = '', hoverCursor = 'basic';
  bool loading = false, back = false, forward = false;
  bool hasPage = false, hasSelection = false, editing = false;
  String? error;
  Timer? errorTimer;

  void clearHover() {
    hoverUrl = '';
    hoverCursor = 'basic';
  }

  void clearError() {
    errorTimer?.cancel();
    error = null;
  }

  void dispose() {
    errorTimer?.cancel();
    address.dispose();
    search.dispose();
  }
}

class _BrowserTabStrip extends StatefulWidget {
  const _BrowserTabStrip({
    required this.tabs,
    required this.current,
    required this.onSelect,
    required this.onClose,
    required this.onNew,
  });

  final List<_BrowserTab> tabs;
  final _BrowserTab current;
  final ValueChanged<_BrowserTab> onSelect, onClose;
  final VoidCallback onNew;

  @override
  State<_BrowserTabStrip> createState() => _BrowserTabStripState();
}

class _BrowserTabStripState extends State<_BrowserTabStrip> {
  final scroll = ScrollController();
  double? lastWidth;

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  void _revealCurrent() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scroll.hasClients) return;
      final target = widget.current.anchor.currentContext?.findRenderObject();
      if (target == null || !target.attached) return;
      scroll.position.ensureVisible(target, alignment: .5);
    });
  }

  @override
  void didUpdateWidget(_BrowserTabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.current != oldWidget.current) _revealCurrent();
  }

  String _title(_BrowserTab tab) =>
      tab.title.isEmpty ? _ui(context, '新标签页') : tab.title;

  Widget _tab(_BrowserTab tab, double width) {
    final active = tab == widget.current;
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final title = _title(tab);
    final color = active
        ? theme.colorScheme.onSurface
        : theme.colorScheme.onSurfaceVariant;
    return SizedBox(
      key: tab.anchor,
      width: width,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
        child: Material(
          color: active
              ? (dark ? const Color(0xff454549) : Colors.white)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          elevation: active ? 1 : 0,
          shadowColor: Colors.black26,
          child: Semantics(
            selected: active,
            child: InkWell(
              key: ValueKey('browser-tab-${tab.id}'),
              borderRadius: BorderRadius.circular(8),
              onTap: () => widget.onSelect(tab),
              child: Row(
                children: [
                  const SizedBox(width: 9),
                  if (tab.loading)
                    const SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.5),
                    )
                  else
                    Icon(
                      tab.hasPage
                          ? Icons.public_rounded
                          : Icons.explore_outlined,
                      size: 15,
                      color: active ? const Color(0xff358afb) : color,
                    ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Tooltip(
                      message: title,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          letterSpacing: 0,
                          color: color,
                          fontWeight: active
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                  IconButton(
                    key: ValueKey('browser-close-tab-${tab.id}'),
                    tooltip: _ui(context, '关闭标签页'),
                    constraints: const BoxConstraints.tightFor(
                      width: 26,
                      height: 26,
                    ),
                    padding: EdgeInsets.zero,
                    onPressed: () => widget.onClose(tab),
                    icon: Icon(Icons.close_rounded, size: 14, color: color),
                  ),
                  const SizedBox(width: 2),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      color: dark ? const Color(0xff2b2b2e) : const Color(0xffe9e9ec),
      child: Row(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (_, bounds) {
                if (lastWidth != bounds.maxWidth) {
                  lastWidth = bounds.maxWidth;
                  _revealCurrent();
                }
                final width = (bounds.maxWidth / widget.tabs.length).clamp(
                  136.0,
                  245.0,
                );
                return SingleChildScrollView(
                  controller: scroll,
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [for (final tab in widget.tabs) _tab(tab, width)],
                  ),
                );
              },
            ),
          ),
          IconButton(
            key: const ValueKey('browser-new-tab'),
            tooltip: _ui(context, '新建标签页'),
            onPressed: widget.onNew,
            icon: const Icon(Icons.add_rounded, size: 20),
          ),
          PopupMenuButton<_BrowserTab>(
            key: const ValueKey('browser-all-tabs'),
            tooltip: _ui(context, '所有标签页'),
            position: PopupMenuPosition.under,
            initialValue: widget.current,
            itemBuilder: (_) => [
              for (final tab in widget.tabs)
                PopupMenuItem(
                  key: ValueKey('browser-menu-tab-${tab.id}'),
                  height: 34,
                  value: tab,
                  child: Row(
                    children: [
                      SizedBox(
                        width: 22,
                        child: tab == widget.current
                            ? const Icon(Icons.check_rounded, size: 16)
                            : null,
                      ),
                      Expanded(
                        child: Text(
                          _title(tab),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            onSelected: widget.onSelect,
            child: const SizedBox(
              width: 30,
              height: 32,
              child: Icon(Icons.keyboard_arrow_down_rounded, size: 19),
            ),
          ),
        ],
      ),
    );
  }
}
