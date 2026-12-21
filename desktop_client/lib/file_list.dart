part of 'main.dart';

enum _FileColumn {
  name('名称'),
  size('大小'),
  kind('类型'),
  permissions('读写权限'),
  modified('修改时间');

  const _FileColumn(this.label);
  final String label;
}

extension _FinderList on _FilesPanelState {
  static const _check = 24.0;
  static const _icon = 18.0;
  static const _gap = 5.0;
  static const _actions = 44.0;

  // 表头和数据行共享列宽。窄窗口保留名称、大小和尽可能多的日期信息。
  Widget _columns(double width, Widget Function(_FileColumn) cell) => Row(
    children: [
      Expanded(child: cell(_FileColumn.name)),
      if (width >= 300)
        SizedBox(width: width >= 615 ? 96 : 76, child: cell(_FileColumn.size)),
      if (width >= 515)
        SizedBox(
          width: (width * .27).clamp(104.0, 208.0),
          child: cell(_FileColumn.kind),
        ),
      if (width >= 840)
        SizedBox(width: 128, child: cell(_FileColumn.permissions)),
      if (width >= 400)
        SizedBox(
          width: width >= 615 ? 144 : 128,
          child: cell(_FileColumn.modified),
        ),
    ],
  );

  Widget _checkbox(bool checked, ValueChanged<bool?>? onChanged) => SizedBox(
    width: _check,
    child: Transform.scale(
      scale: .76,
      child: Checkbox(
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        value: checked,
        onChanged: onChanged,
      ),
    ),
  );

  Widget finderHeader(List<Map<String, dynamic>> eligible, double width) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final divider = dark ? Colors.white12 : const Color(0xffe4e4e4);
    final all = eligible.isNotEmpty && selected.length == eligible.length;
    Widget headerCell(_FileColumn column) {
      final current = sortColumn == column;
      final color = Theme.of(context).colorScheme.onSurface
          .withValues(alpha: current ? .8 : .56);
      return InkWell(
        onTap: () => updateFiles(() {
          sortAscending = !current || !sortAscending;
          sortColumn = column;
        }),
        child: Row(
          children: [
            if (column != _FileColumn.name) ...[
              Container(width: 1, height: 16, color: divider),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Text(
                _ui(context, column.label),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  letterSpacing: 0,
                  color: color,
                  fontWeight: current ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ),
            if (current) ...[
              const SizedBox(width: 3),
              Icon(
                sortAscending ? Icons.arrow_upward : Icons.arrow_downward,
                size: 11,
                color: color,
              ),
            ],
          ],
        ),
      );
    }

    return Container(
      height: 28,
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: divider)),
      ),
      child: Row(
        children: [
          if (!writable || eligible.isEmpty)
            const SizedBox(width: _check)
          else
            _FinderHover(
              builder: (hover) => Opacity(
                opacity: hover || all ? 1 : 0,
                child: _checkbox(
                  all,
                  busy ? null : (checked) => selectAllFiles(checked == true),
                ),
              ),
            ),
          const SizedBox(width: _icon + _gap),
          Expanded(child: _columns(width, headerCell)),
          const SizedBox(width: _actions),
        ],
      ),
    );
  }

  String fileKind(Map<String, dynamic> row, bool en) {
    if (row['kind'] == 'dir') return en ? 'Folder' : '文件夹';
    if (row['kind'] != 'file') return en ? 'Other' : '其他';
    final ext = extensionOf(row['name']);
    final category = _fileCategory(ext).$2;
    final label = en
        ? switch (category) {
            '文档' => 'document',
            '图片' => 'image',
            '压缩包' => 'archive',
            '音频' => 'audio',
            '视频' => 'video',
            '表格' => 'spreadsheet',
            '演示文稿' => 'presentation',
            '脚本' => 'script',
            '配置' => 'configuration',
            '数据库' => 'database',
            _ => 'file',
          }
        : category;
    if (ext.isEmpty) return en ? 'File' : '文件';
    return category == 'PDF' ? 'PDF' : '${ext.toUpperCase()} $label';
  }

  String _modifiedTime(Object? value) {
    if (value is! num) return value is String ? value : '—';
    final date = DateTime.fromMillisecondsSinceEpoch((value * 1000).round());
    final now = DateTime.now();
    final en = _english(context);
    final day = DateUtils.isSameDay(date, now)
        ? (en ? 'Today' : '今天')
        : DateUtils.isSameDay(date, DateTime(now.year, now.month, now.day - 1))
        ? (en ? 'Yesterday' : '昨天')
        : date.toString().substring(0, 10);
    return '$day ${date.toString().substring(11, 16)}';
  }

  Widget finderList(List<Map<String, dynamic>> items, double width) =>
      ListView.builder(
        padding: const EdgeInsets.only(top: 5, bottom: 12),
        itemCount: items.length,
        itemBuilder: (_, i) => _finderRow(items[i], width, i.isOdd),
      );

  // 长名称从中间省略，扩展名和版本号仍可辨认。重命名始终使用完整名称。
  Widget _listName(String name, TextStyle style) {
    if (renaming == name || name.length < 12) {
      return fileName(name, style: style);
    }
    return LayoutBuilder(
      builder: (context, bounds) {
        final scale = MediaQuery.textScalerOf(context);
        final size = scale.scale(style.fontSize!);
        if (name.length * size <= bounds.maxWidth ||
            bounds.maxWidth < size * 3) {
          return fileName(name, style: style);
        }
        final tailLength = (bounds.maxWidth * .56 / size).floor().clamp(1, 9);
        final tail = name.characters.takeLast(tailLength).toString();
        return Semantics(
          label: name,
          excludeSemantics: true,
          child: Row(
            children: [
              Flexible(
                child: Text(
                  name.substring(0, name.length - tail.length),
                  textWidthBasis: TextWidthBasis.longestLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
              Text(tail, maxLines: 1, style: style),
            ],
          ),
        );
      },
    );
  }

  Widget _finderRow(Map<String, dynamic> row, double width, bool stripe) {
    final name = row['name'] as String;
    final dir = row['kind'] == 'dir', file = row['kind'] == 'file';
    final picked = selected.contains(name);
    final active = writable && !busy && (file || dir);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final primary = picked || dark ? Colors.white : const Color(0xff252529);
    final secondary = picked
        ? Colors.white
        : dark
        ? const Color(0xffc0c0c6)
        : const Color(0xff79797b);
    final permissions = '${row['permissions'] ?? '—'}';
    final modified = _modifiedTime(row['modified']);
    final size = dir ? '—' : _formatSize(row['bytes']);
    final kind = fileKind(row, _english(context));
    final style = TextStyle(
      fontSize: 13,
      height: 1.2,
      letterSpacing: 0,
      color: secondary,
      fontWeight: FontWeight.w400,
    );
    Widget cell(_FileColumn column) {
      if (column == _FileColumn.name) {
        return Padding(
          padding: const EdgeInsets.only(right: 6),
          child: _listName(
            name,
            style.copyWith(
              fontFamily: defaultTargetPlatform == TargetPlatform.macOS
                  ? '.SF UI Text'
                  : null,
              fontFamilyFallback: defaultTargetPlatform == TargetPlatform.macOS
                  ? const ['sans-serif']
                  : null,
              color: primary,
            ),
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.only(left: 7, right: 6),
        child: Text(
          switch (column) {
            _FileColumn.size => size,
            _FileColumn.kind => kind,
            _FileColumn.permissions => permissions,
            _FileColumn.modified => modified,
            _FileColumn.name => name,
          },
          textAlign: column == _FileColumn.size
              ? TextAlign.right
              : TextAlign.left,
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
          style: style,
        ),
      );
    }

    final open =
        !busy && (dir || (file && (writable || canPreviewHome(path, name))))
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
        child: Tooltip(
          message: '$name\n$kind · $size · $permissions · $modified',
          child: Row(
            children: [
              fileIcon(row, path, size: _icon),
              const SizedBox(width: _gap),
              Expanded(child: _columns(width, cell)),
            ],
          ),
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
      child: SizedBox(
        width: 22,
        child: Icon(Icons.more_horiz, size: 17, color: secondary),
      ),
    );
    final height = renaming == name ? 28.0 : 20.0;
    return KeyedSubtree(
      key: _rowKey(name),
      child: dropRow(
        dir ? join(path, name) : path,
        _FinderHover(
          builder: (hover) => ListTile(
            selected: picked,
            tileColor: hover
                ? (dark ? Colors.white12 : const Color(0xffe9effc))
                : !stripe
                ? Colors.transparent
                : dark
                ? const Color(0x0affffff)
                : const Color(0xfff5f5f5),
            selectedTileColor: dark
                ? const Color(0xff275fb1)
                : const Color(0xff3862ed),
            minVerticalPadding: 0,
            contentPadding: EdgeInsets.zero,
            minTileHeight: height,
            title: SizedBox(
              height: height,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Opacity(
                    opacity: hover && active ? 1 : 0,
                    child: _checkbox(
                      picked,
                      active ? (_) => selectEntry(name, toggle: true) : null,
                    ),
                  ),
                  Expanded(child: content),
                  if (active)
                    Opacity(opacity: hover ? 1 : 0, child: menu)
                  else
                    const SizedBox(width: 22),
                  SizedBox(
                    width: 22,
                    child: open == null
                        ? null
                        : Opacity(
                            opacity: hover || dir ? 1 : 0,
                            child: IconButton(
                              padding: EdgeInsets.zero,
                              tooltip: _english(context) ? 'Open' : '打开',
                              onPressed: open,
                              icon: Icon(
                                Icons.chevron_right_rounded,
                                color: secondary,
                                size: 17,
                              ),
                            ),
                          ),
                  ),
                ],
              ),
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
  bool hovered = false, focused = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => hovered = true),
    onExit: (_) => setState(() => hovered = false),
    child: Focus(
      canRequestFocus: false,
      onFocusChange: (value) => setState(() => focused = value),
      child: widget.builder(hovered || focused),
    ),
  );
}
