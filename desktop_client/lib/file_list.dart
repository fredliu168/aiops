part of 'main.dart';

extension _FinderList on _FilesPanelState {
  // 宽窗口把详情拆成可排序的列，标题和数据共用同一组列宽。
  static const _inset = 14.0;
  static const _icon = 42.0;
  static const _gap = 14.0;
  static const _check = 32.0;
  static const _actions = 128.0;

  Widget _columns(Widget name, Widget size, Widget permissions, Widget time) =>
      Row(
        children: [
          Expanded(child: name),
          SizedBox(width: 96, child: size),
          SizedBox(width: 112, child: permissions),
          SizedBox(width: 156, child: time),
        ],
      );

  Widget _checkbox(bool checked, ValueChanged<bool?>? onChanged) => SizedBox(
    width: _check,
    child: Checkbox(
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      side: BorderSide(
        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .28),
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      value: checked,
      onChanged: onChanged,
    ),
  );

  Widget finderHeader(List<Map<String, dynamic>> eligible, double width) {
    if (!showFileColumns(width)) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: _inset),
      child: Row(
        children: [
          _checkbox(
            eligible.isNotEmpty && selected.length == eligible.length,
            busy || !writable || eligible.isEmpty
                ? null
                : (checked) => updateFiles(() {
                    selected.clear();
                    if (checked == true) {
                      selected.addAll(eligible.map((e) => e['name'] as String));
                    }
                  }),
          ),
          const SizedBox(width: _icon + _gap),
          Expanded(
            child: _columns(
              headerCell('名称', 0),
              headerCell('大小', 1),
              headerCell('读写权限', 2),
              headerCell('修改时间', 3),
            ),
          ),
          const SizedBox(width: _actions),
        ],
      ),
    );
  }

  Widget finderList(List<Map<String, dynamic>> items) => LayoutBuilder(
    builder: (_, bounds) {
      final wide = showFileColumns(bounds.maxWidth);
      return ListView.builder(
        padding: EdgeInsets.fromLTRB(_inset, wide ? 2 : 22, _inset, 12),
        itemCount: items.length,
        itemBuilder: (_, i) => _finderRow(items[i], wide, i.isOdd),
      );
    },
  );

  Widget _finderRow(Map<String, dynamic> row, bool wide, bool stripe) {
    final name = row['name'] as String;
    final dir = row['kind'] == 'dir', file = row['kind'] == 'file';
    final picked = selected.contains(name);
    final active = writable && !busy && (file || dir);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final primary = dark ? Colors.white : const Color(0xff252529);
    final secondary = dark ? const Color(0xffb7b7be) : const Color(0xff6b6b74);
    final modified = switch (row['modified']) {
      num seconds => DateTime.fromMillisecondsSinceEpoch(
        (seconds * 1000).round(),
      ).toString().split('.').first,
      String time => time,
      _ => '—',
    };
    final permissions = '${row['permissions'] ?? '—'}';
    final size = dir ? '—' : _formatSize(row['bytes']);
    final ext = extensionOf(name);
    final type = dir
        ? (_english(context) ? 'Folder' : '文件夹')
        : file
        ? [if (ext.isNotEmpty) ext.toUpperCase(), _ui(context, '文件')].join(' ')
        : (_english(context) ? 'Other' : '其他');
    final displayTime = row['modified'] is num
        ? modified.substring(0, 16)
        : modified;
    final info = [
      type,
      if (size != '—') size,
      if (permissions != '—') permissions,
      if (displayTime != '—') displayTime,
    ].join(' · ');
    Widget detail(String text) => Text(
      text,
      overflow: TextOverflow.ellipsis,
      maxLines: 1,
      style: TextStyle(
        fontSize: wide ? 12 : 11,
        height: 1.3,
        letterSpacing: 0,
        fontWeight: FontWeight.w400,
        color: secondary,
      ),
    );
    final label = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        fileName(
          name,
          style: TextStyle(
            fontFamily: defaultTargetPlatform == TargetPlatform.macOS
                ? '.SF UI Text'
                : null,
            fontFamilyFallback: const ['sans-serif'],
            fontSize: 13,
            height: 1.3,
            letterSpacing: 0,
            color: primary,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        if (wide) detail(type) else Tooltip(message: info, child: detail(info)),
      ],
    );
    final check = _checkbox(
      picked,
      active ? (_) => selectEntry(name, toggle: true) : null,
    );
    final open = !busy && (dir || (file && writable))
        ? () => run(() => openEntry(row, name))
        : null;
    final content = Listener(
      behavior: HitTestBehavior.opaque,
      // 不等待双击超时，单击后立即允许 ⌘C、回车或拖出下载。
      onPointerDown: !active || renaming == name
          ? null
          : (event) {
              if (event.buttons != 1) return;
              pressedWasSelected =
                  !modifyingSelection && selected.length == 1 && picked;
              if (!pressedWasSelected) selectEntry(name);
            },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: open,
        onTap: !active
            ? null
            : () {
                if (pressedWasSelected) {
                  pressedWasSelected = false;
                  startRename(name);
                }
              },
        child: Row(
          children: [
            if (!wide) const SizedBox(width: 6),
            entryIcon(name, row['kind'], size: _icon),
            const SizedBox(width: _gap),
            Expanded(
              child: wide
                  ? _columns(
                      label,
                      detail(size),
                      detail(permissions),
                      detail(modified),
                    )
                  : label,
            ),
          ],
        ),
      ),
    );
    final menu = MacMenuButton<String>(
      enabled: active,
      tooltip: _ui(context, '更多操作'),
      entries: () => rowMenuItems(
        file: file,
        dir: dir,
        editable: file && (row['bytes'] ?? 0) <= _FilesPanelState.chunk,
        name: name,
        icon: true,
      ),
      onSelected: (v) => run(() => rowAction(v, row, name)),
      child: SizedBox.square(
        dimension: 30,
        child: Icon(Icons.more_horiz, size: 18, color: secondary),
      ),
    );

    return KeyedSubtree(
      key: _rowKey(name),
      child: dropRow(
        dir ? join(path, name) : path,
        _FinderHover(
          builder: (hover) => ListTile(
            selected: picked,
            tileColor: hover
                ? primary.withValues(alpha: .045)
                : !stripe
                ? Colors.transparent
                : dark
                ? const Color(0x0affffff)
                : const Color(0xfffafafc),
            selectedTileColor: dark
                ? const Color(0xff264569)
                : const Color(0xffe2efff),
            minVerticalPadding: 0,
            contentPadding: EdgeInsets.zero,
            minTileHeight: 61,
            title: Row(
              children: [
                if (wide) check,
                Expanded(child: SizedBox(height: 61, child: content)),
                if (wide)
                  SizedBox(
                    width: _actions - 28,
                    child: Row(
                      children: [
                        if (active) menu,
                        if (active && (hover || picked)) ...[
                          tool(
                            '下载',
                            Icons.download_outlined,
                            () => download([row]),
                          ),
                          tool(
                            '删除',
                            Icons.delete_outline,
                            () => run(() => remove([row])),
                            danger: true,
                          ),
                        ],
                      ],
                    ),
                  )
                else if (active)
                  Visibility(
                    visible: hover || picked,
                    maintainState: true,
                    maintainAnimation: true,
                    maintainSize: true,
                    child: Row(children: [check, menu]),
                  ),
                SizedBox(
                  width: 28,
                  height: 32,
                  child: open == null
                      ? null
                      : IconButton(
                          padding: EdgeInsets.zero,
                          tooltip: _english(context) ? 'Open' : '打开',
                          onPressed: open,
                          icon: Icon(
                            Icons.chevron_right_rounded,
                            color: secondary,
                            size: 19,
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
        folder: dir,
        entry: row,
        sourceDir: path,
      ),
    );
  }
}

/// 鼠标移动仅重绘所在行，不触发整个列表重新排序。
class _FinderHover extends StatefulWidget {
  const _FinderHover({required this.builder});
  final Widget Function(bool) builder;

  @override
  State<_FinderHover> createState() => _FinderHoverState();
}

class _FinderHoverState extends State<_FinderHover> {
  bool hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => hovered = true),
    onExit: (_) => setState(() => hovered = false),
    child: widget.builder(hovered),
  );
}
