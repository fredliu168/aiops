part of 'main.dart';

enum _FileColumn {
  name('名称', 80),
  size('大小', 64),
  kind('类型', 64),
  permissions('读写权限', 84),
  modified('修改时间', 88);

  const _FileColumn(this.label, this.minWidth);
  final String label;
  final double minWidth;
}

typedef _ColumnWidths = Map<_FileColumn, double>;

mixin _FinderPresentation<T extends StatefulWidget> on State<T> {
  bool get busy;
  bool get writable;
  bool get canNavigate;
  Set<String> get selected;
  void selectAllFiles(bool all);
  _FileColumn sortColumn = _FileColumn.name;
  bool sortAscending = true;

  // 每个文件窗口独立保存列宽。拖动只更新表头和可见行，避免反复排序整个目录。
  final _columnWidths = ValueNotifier<_ColumnWidths>({});
  late ({double x, _ColumnWidths widths, _ColumnWidths saved}) _columnDrag;

  @override
  void dispose() {
    _columnWidths.dispose();
    super.dispose();
  }

  // 保存打开菜单时的路径，复制文本无需下载或切换到条目所在目录。
  MacMenuEntry<String> copyPathEntry(
    String fullPath, {
    required bool directory,
    bool icon = false,
  }) => MacMenuEntry<String>.item(
    directory ? '复制文件夹路径' : '复制文件路径',
    icon: icon ? Icons.content_copy_outlined : null,
    onSelected: () async {
      var message = '路径已复制';
      try {
        await Clipboard.setData(ClipboardData(text: fullPath));
      } catch (_) {
        message = '复制失败';
      }
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(_ui(context, message))));
    },
  );

  void showPathMenu(
    Offset position,
    String fullPath, {
    bool directory = false,
  }) {
    showMacMenu<String>(
      context: context,
      position: position,
      entries: [copyPathEntry(fullPath, directory: directory)],
    );
  }

  void sortFiles(List<Map<String, dynamic>> list) {
    final en = _english(context);
    String name(Map<String, dynamic> row) => '${row['name']}'.toLowerCase();
    list.sort((a, b) {
      final result = switch (sortColumn) {
        _FileColumn.kind => fileKind(a, en).compareTo(fileKind(b, en)),
        _FileColumn.size => ((a['bytes'] as num?) ?? -1).compareTo(
          (b['bytes'] as num?) ?? -1,
        ),
        _FileColumn.permissions => '${a['permissions'] ?? ''}'.compareTo(
          '${b['permissions'] ?? ''}',
        ),
        _FileColumn.modified => ((a['modified'] as num?) ?? 0).compareTo(
          (b['modified'] as num?) ?? 0,
        ),
        _FileColumn.name => name(a).compareTo(name(b)),
      };
      if (result != 0) return sortAscending ? result : -result;
      return name(a).compareTo(name(b));
    });
  }

  Widget finderToolbarFrame(
    double sidebarWidth,
    _MacWindowToolbar? chrome,
    Widget controls,
  ) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final left = sidebarWidth > 0
        ? sidebarWidth
        : (chrome == null ? 0.0 : 80.0);
    return SizedBox(
      height: 52,
      child: Stack(
        alignment: Alignment.centerLeft,
        children: [
          if (sidebarWidth > 0)
            SizedBox(
              width: sidebarWidth,
              height: 52,
              child: ColoredBox(
                color: dark ? const Color(0xff29292c) : const Color(0xffeeeeee),
              ),
            ),
          if (chrome != null) ...[
            Positioned.fill(child: chrome.dragArea),
            Positioned(
              left: 18,
              child: Transform.scale(scale: 1.14, child: chrome.controls),
            ),
          ],
          Padding(
            padding: EdgeInsets.only(left: left + 7, right: 8),
            child: controls,
          ),
        ],
      ),
    );
  }

  Widget _sidebarRow(
    String label,
    IconData icon,
    VoidCallback onTap, {
    required bool active,
    bool navigation = false,
    Widget? disclosure,
    int depth = 0,
  }) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(9);
    final iconColor = disclosure == null
        ? (dark ? const Color(0xff5aa6ff) : const Color(0xff2674ff))
        : (dark ? const Color(0xffb6b6bd) : const Color(0xff85858b));
    return Ink(
      height: 32,
      decoration: BoxDecoration(
        borderRadius: radius,
        color: active
            ? (dark ? const Color(0xff48484b) : const Color(0xffdbdbdb))
            : null,
      ),
      child: InkWell(
        onTap: busy && !(navigation && canNavigate) ? null : onTap,
        borderRadius: radius,
        child: Row(
          children: [
            SizedBox(width: 9 + min(depth, 6) * 9.0),
            Icon(icon, size: 20, color: iconColor),
            const SizedBox(width: 7),
            Expanded(
              child: Tooltip(
                message: label,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    letterSpacing: 0,
                    color: dark
                        ? const Color(0xffececf0)
                        : const Color(0xff141414),
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
            ),
            if (disclosure != null)
              IconTheme.merge(
                data: IconThemeData(color: iconColor),
                child: disclosure,
              )
            else
              const SizedBox(width: 7),
          ],
        ),
      ),
    );
  }

  /// 文件后缀（不含点），没有后缀时返回空串。
  String extensionOf(String name) {
    final base = name.toLowerCase().split('/').last;
    final dot = base.lastIndexOf('.');
    return dot > 0 ? base.substring(dot + 1) : '';
  }

  (IconData, String) _fileCategory(String ext) => switch (ext) {
    _ when imageFileExtensions.contains(ext) || ext == 'svg' => (
      Icons.image_outlined,
      '图片',
    ),
    _ when audioExtensions.contains(ext) => (Icons.audiotrack, '音频'),
    'mp4' || 'mov' || 'mkv' || 'avi' || 'webm' => (Icons.movie_outlined, '视频'),
    'pdf' => (Icons.picture_as_pdf, 'PDF'),
    'xls' || 'xlsx' || 'csv' || 'ods' => (Icons.table_chart_outlined, '表格'),
    'ppt' || 'pptx' || 'odp' => (Icons.slideshow, '演示文稿'),
    'doc' ||
    'docx' ||
    'txt' ||
    'md' ||
    'rtf' ||
    'odt' => (Icons.description_outlined, '文档'),
    'tar' ||
    'zip' ||
    '7z' ||
    'gz' ||
    'rar' ||
    'xz' ||
    'bz2' ||
    'tgz' => (Icons.archive_outlined, '压缩包'),
    'sh' || 'bat' || 'ps1' || 'zsh' => (Icons.terminal, '脚本'),
    'db' || 'sqlite' || 'sqlite3' || 'sql' => (Icons.storage, '数据库'),
    'json' ||
    'yaml' ||
    'yml' ||
    'ini' ||
    'conf' ||
    'toml' ||
    'env' => (Icons.tune, '配置'),
    'dart' ||
    'py' ||
    'js' ||
    'ts' ||
    'rs' ||
    'go' ||
    'java' ||
    'c' ||
    'cpp' ||
    'h' ||
    'html' ||
    'css' ||
    'swift' ||
    'xml' => (Icons.code, '代码'),
    _ => (Icons.insert_drive_file_outlined, '文件'),
  };

  Widget entryIcon(
    String name,
    String kind, {
    bool open = false,
    double size = 24,
  }) {
    if (kind == 'dir') {
      return Image.asset(
        'assets/macos-icons/folder.png',
        width: size,
        height: size,
        semanticLabel: _ui(context, '目录'),
      );
    }
    final lower = name.toLowerCase();
    final ext = lower.contains('.') ? lower.split('.').last : '';
    final (icon, label) = _fileCategory(ext);
    final asset = switch (ext) {
      // 具体到 Excel 的表格用 Excel 图标，其它表格（csv/ods）仍是 Numbers。
      'py' => 'python',
      'txt' => 'txt',
      'xls' || 'xlsx' => 'excel',
      _ => switch (label) {
        '文档' => 'text',
        '图片' => 'image',
        '音频' => 'audio',
        '视频' => 'video',
        'PDF' => 'pdf',
        '表格' => 'sheet',
        '演示文稿' => 'slides',
        '压缩包' => 'archive',
        '脚本' => 'shell',
        '数据库' => 'database',
        '配置' => 'config',
        '代码' => 'code',
        _ => 'file',
      },
    };
    return Image.asset(
      'assets/macos-icons/$asset.png',
      width: size,
      height: size,
      semanticLabel: label,
      errorBuilder: (_, _, _) => Icon(icon, size: size, color: muted),
    );
  }

  static const _check = 24.0;
  static const _icon = 18.0;
  static const _gap = 5.0;
  static const _actions = 44.0;

  // 从分隔线附近逐列腾出空间，拖宽名称时也能利用类型、日期等列的余量。
  double _shrinkColumns(
    _ColumnWidths widths,
    Iterable<_FileColumn> columns,
    double amount,
  ) {
    var remaining = amount;
    for (final column in columns) {
      if (remaining <= 0) break;
      final width = widths[column]!;
      final take = min(remaining, width - column.minWidth);
      widths[column] = width - take;
      remaining -= take;
    }
    return amount - remaining;
  }

  _ColumnWidths _layoutColumns(double width, _ColumnWidths saved) {
    final widths = <_FileColumn, double>{
      if (width >= 300)
        _FileColumn.size: saved[_FileColumn.size] ?? (width >= 615 ? 96 : 76),
      if (width >= 515)
        _FileColumn.kind:
            saved[_FileColumn.kind] ?? (width * .27).clamp(104.0, 208.0),
      if (width >= 840)
        _FileColumn.permissions: saved[_FileColumn.permissions] ?? 128,
      if (width >= 400)
        _FileColumn.modified:
            saved[_FileColumn.modified] ?? (width >= 615 ? 144 : 128),
    };
    // 缩窄窗口时临时压缩其它列，放大后恢复用户设置。
    final space = width - _check - _icon - _gap - _actions;
    final name = widths.values.fold(space, (left, w) => left - w);
    final freed = _shrinkColumns(
      widths,
      widths.keys,
      _FileColumn.name.minWidth - name,
    );
    return {_FileColumn.name: max(0.0, name + freed), ...widths};
  }

  void _resizeColumn(_FileColumn right, double x) {
    final widths = {..._columnDrag.widths};
    final columns = widths.keys.toList();
    final index = columns.indexOf(right);
    if (index <= 0) return;
    final delta = x - _columnDrag.x;
    final growing = delta > 0 ? columns[index - 1] : right;
    final shrinking = delta > 0
        ? columns.skip(index)
        : columns.sublist(0, index).reversed;
    final freed = _shrinkColumns(widths, shrinking, delta.abs());
    widths[growing] = widths[growing]! + freed;
    // 只记住用户调整的列，其余列继续自适应，名称列占满剩余空间。
    _columnWidths.value = {
      ..._columnDrag.saved,
      for (final column in columns.skip(1))
        if (widths[column] != _columnDrag.widths[column])
          column: widths[column]!,
    };
  }

  Widget _columnDivider(
    _FileColumn column,
    double left,
    Color color,
    _ColumnWidths widths,
  ) => Positioned(
    key: ValueKey(column),
    left: left - 5,
    top: 0,
    bottom: 0,
    width: 11,
    child: MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: (event) {
          _columnDrag = (
            x: event.globalPosition.dx,
            widths: widths,
            saved: _columnWidths.value,
          );
        },
        onHorizontalDragUpdate: (event) =>
            _resizeColumn(column, event.globalPosition.dx),
        child: _FinderHover(
          builder: (hover) => Center(
            child: Container(
              width: hover ? 2 : 1,
              height: 16,
              color: hover ? Theme.of(context).colorScheme.primary : color,
            ),
          ),
        ),
      ),
    ),
  );

  Widget _columns(
    double width,
    Widget Function(_FileColumn) cell, {
    Color? divider,
  }) => ValueListenableBuilder(
    valueListenable: _columnWidths,
    builder: (context, saved, _) {
      final widths = _layoutColumns(width, saved);
      final row = Row(
        children: [
          for (final entry in widths.entries)
            SizedBox(width: entry.value, child: cell(entry.key)),
        ],
      );
      if (divider == null) return row;
      final children = <Widget>[row];
      var left = widths[_FileColumn.name]!;
      for (final column in widths.keys.skip(1)) {
        children.add(_columnDivider(column, left, divider, widths));
        left += widths[column]!;
      }
      return Stack(fit: StackFit.expand, children: children);
    },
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

  Widget finderHeader(int eligible, double width) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final divider = dark ? Colors.white12 : const Color(0xffe4e4e4);
    final all = eligible > 0 && selected.length == eligible;
    Widget headerCell(_FileColumn column) {
      final current = sortColumn == column;
      final color = Theme.of(context).colorScheme.onSurface
          .withValues(alpha: current ? .8 : .56);
      return InkWell(
        onTap: () => setState(() {
          sortAscending = !current || !sortAscending;
          sortColumn = column;
        }),
        child: Row(
          children: [
            if (column != _FileColumn.name) const SizedBox(width: 7),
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
          if (!writable || eligible == 0)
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
          Expanded(child: _columns(width, headerCell, divider: divider)),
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

  Color finderSecondary(bool picked) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return picked
        ? Colors.white
        : dark
        ? const Color(0xffc0c0c6)
        : const Color(0xff79797b);
  }

  Widget finderCells(
    Map<String, dynamic> row,
    double width,
    bool picked,
    Widget icon,
    Widget Function(String, TextStyle) nameBuilder,
  ) {
    final name = row['name'] as String;
    final dir = row['kind'] == 'dir';
    final dark = Theme.of(context).brightness == Brightness.dark;
    final primary = picked || dark ? Colors.white : const Color(0xff252529);
    final secondary = finderSecondary(picked);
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
          child: nameBuilder(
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

    return Tooltip(
      message: '$name\n$kind · $size · $permissions · $modified',
      child: Row(
        children: [
          icon,
          const SizedBox(width: _gap),
          Expanded(child: _columns(width, cell)),
        ],
      ),
    );
  }

  Widget finderTile({
    required bool picked,
    required bool active,
    required bool stripe,
    required double height,
    required bool dir,
    required VoidCallback? open,
    required VoidCallback toggle,
    required Widget content,
    Widget? menu,
  }) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final secondary = finderSecondary(picked);
    return _FinderHover(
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
                child: _checkbox(picked, active ? (_) => toggle() : null),
              ),
              Expanded(child: content),
              if (menu != null)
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
    );
  }
}

extension _FinderList on _FilesPanelState {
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
        child: finderCells(
          row,
          width,
          picked,
          fileIcon(row, path, size: 18),
          _listName,
        ),
      ),
    );
    final secondary = finderSecondary(picked);
    final menu = MacMenuButton<String>(
      enabled: !busy && (file || dir),
      tooltip: _ui(context, '更多操作'),
      entries: () => rowMenuItems(
        parent: path,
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
        finderTile(
          picked: picked,
          active: active,
          stripe: stripe,
          height: height,
          dir: dir,
          open: open,
          toggle: () => selectEntry(name, toggle: true),
          content: content,
          menu: menu.enabled ? menu : null,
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
