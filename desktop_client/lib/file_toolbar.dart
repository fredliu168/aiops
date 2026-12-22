part of 'main.dart';

enum _FileInput { path, search }

/// Thin, monochrome strokes for the file window's toolbar.
class _FinderIcon extends StatelessWidget {
  const _FinderIcon(this.path);
  final String path;

  static const grid = _FinderIcon(
    'M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z',
  );
  static const list = _FinderIcon(
    'M3 6h1 M3 12h1 M3 18h1 M8 6h13 M8 12h13 M8 18h13',
  );
  static const sidebar = _FinderIcon(
    'M4 4h16q2 0 2 2v12q0 2-2 2H4q-2 0-2-2V6q0-2 2-2z M8 4v16',
  );
  static const gallery = _FinderIcon(
    'M4 4h16q2 0 2 2v8q0 2-2 2H4q-2 0-2-2V6q0-2 2-2z '
    'M2 20h2 M8 20h2 M14 20h2 M20 20h2',
  );
  static const sort = _FinderIcon(
    'M2 4h20 M2 8h4v4H2z M10 8h4v4h-4z M18 8h4v4h-4z '
    'M2 16h20 M2 20h4 M10 20h4 M18 20h4',
  );
  static const upload = _FinderIcon(
    'M8 9H5q-2 0-2 2v9q0 2 2 2h14q2 0 2-2v-9q0-2-2-2h-3 '
    'M12 15V2 M7.5 6.5 12 2l4.5 4.5',
  );
  static const download = _FinderIcon(
    'M3 14v6q0 2 2 2h14q2 0 2-2v-6 '
    'M12 2v14 M7.5 11.5 12 16l4.5-4.5',
  );
  static const search = _FinderIcon(
    'M17 10a7 7 0 1 1-14 0a7 7 0 1 1 14 0 M15 15l6 6',
  );

  @override
  Widget build(BuildContext context) => SvgPicture.string(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
    '<path d="$path" fill="none" stroke="black" stroke-width="1.7" '
    'stroke-linejoin="round" stroke-linecap="round"/></svg>',
    width: 20,
    height: 20,
    colorFilter: ColorFilter.mode(
      IconTheme.of(context).color!,
      BlendMode.srcIn,
    ),
  );
}

extension _FinderToolbar on _FilesPanelState {
  void _showInput(_FileInput? input) {
    updateFiles(() {
      activeInput = input;
      if (input == null) location.text = '/$path';
    });
    if (input == null) {
      _pasteFocus.requestFocus();
      return;
    }
    final go = input == _FileInput.path;
    final controller = go ? location : query;
    controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: controller.text.length,
    );
    (go ? locationFocus : queryFocus).requestFocus();
  }

  bool _inlineFields(double contentWidth) =>
      contentWidth >= 840 &&
      context.getInheritedWidgetOfExactType<_MacWindowToolbar>() == null;

  String get _homeLabel => home == '主目录' ? _ui(context, home) : home;

  Widget _breadcrumbs(List<String> crumbs, Map<String, dynamic>? picked) {
    final color = Theme.of(context).colorScheme.onSurface.withValues(alpha: .6);
    final style = Theme.of(context).textTheme.labelMedium?.copyWith(
      fontSize: 11.5,
      letterSpacing: 0,
      fontWeight: FontWeight.w400,
      color: color,
    );
    final separator = Icon(Icons.chevron_right, size: 13, color: color);
    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i <= crumbs.length; i++) ...[
              if (i > 0) separator,
              TextButton(
                onPressed: canNavigate
                    ? () => openDirectory(crumbs.take(i).join('/'))
                    : null,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 26),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  foregroundColor: color,
                  textStyle: style,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (i == 0)
                      Icon(Icons.dns_outlined, size: 14, color: color)
                    else
                      entryIcon(crumbs[i - 1], 'dir', size: 16),
                    const SizedBox(width: 4),
                    Text(i == 0 ? _homeLabel : crumbs[i - 1], maxLines: 1),
                  ],
                ),
              ),
            ],
            if (picked != null) ...[
              separator,
              entryIcon(picked['name'], picked['kind'], size: 16),
              const SizedBox(width: 4),
              RichText(
                text: TextSpan(text: picked['name'], style: style),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 各工具组共用描边与内间距，按钮保留独立的悬停和键盘焦点。
  Widget _group(List<Widget> children, {required bool compact}) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      height: compact ? 34 : 38,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: dark ? Colors.white12 : const Color(0xffe5e5e5),
        ),
        color: dark ? const Color(0xff303034) : const Color(0xfffbfbfb),
        boxShadow: const [
          BoxShadow(
            color: Color(0x08000000),
            blurRadius: 6,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: IconButtonTheme(
        data: IconButtonThemeData(
          style: IconButton.styleFrom(
            foregroundColor: dark ? Colors.white : const Color(0xff18181a),
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            fixedSize: Size(compact ? 25 : 37, compact ? 26 : 30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: const StadiumBorder(),
          ),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: children),
      ),
    );
  }

  Widget _historyButton(int step) {
    final target = _historyIndex + step;
    final enabled = !busy && target >= 0 && target < _history.length;
    return IconButton(
      tooltip: _ui(context, step < 0 ? '后退' : '前进'),
      constraints: const BoxConstraints(maxWidth: 33),
      onPressed: enabled
          ? () => run(() => _browse(_history[target], historyIndex: target))
          : null,
      icon: Icon(
        step < 0 ? Icons.arrow_back_ios_new : Icons.arrow_forward_ios,
        size: 17,
      ),
    );
  }

  Widget _viewButton(bool grid, Widget icon, String label) {
    final current = grid == iconView;
    return Semantics(
      selected: current,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          shape: const StadiumBorder(),
          color: current
              ? Theme.of(context).colorScheme.onSurface.withValues(alpha: .09)
              : Colors.transparent,
        ),
        child: IconButton(
          tooltip: _ui(context, label),
          onPressed: () => updateFiles(() => iconView = grid),
          icon: icon,
        ),
      ),
    );
  }

  Widget _field(
    TextEditingController controller,
    String hint,
    Future<void> Function() submit, {
    FocusNode? focus,
    String? action,
  }) {
    final foreground = Theme.of(context).colorScheme.onSurface;
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(7),
      borderSide: BorderSide.none,
    );
    return SizedBox(
      height: 30,
      child: TextField(
        key: controller == location ? locationField : null,
        focusNode: focus,
        controller: controller,
        readOnly: busy,
        onSubmitted: (_) => run(submit),
        style: const TextStyle(fontSize: 12),
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: foreground.withValues(alpha: .045),
          hintText: _ui(context, hint),
          hintStyle: TextStyle(
            fontSize: 11,
            color: foreground.withValues(alpha: .55),
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 8,
          ),
          suffixIcon: action == null
              ? null
              : tool(
                  action,
                  controller == location ? Icons.arrow_forward : Icons.search,
                  () => run(submit),
                ),
          suffixIconConstraints: const BoxConstraints.tightFor(
            width: 28,
            height: 28,
          ),
          border: border,
          enabledBorder: border,
          focusedBorder: border.copyWith(
            borderSide: const BorderSide(color: brandBlue),
          ),
        ),
      ),
    );
  }

  Widget finderToolbar(
    double width,
    double sidebarWidth,
    _MacWindowToolbar? chrome,
    List<String> crumbs,
    List<Map<String, dynamic>> eligible,
    List<Map<String, dynamic>> picked,
  ) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final left = sidebarWidth > 0
        ? sidebarWidth
        : (chrome == null ? 0.0 : 80.0);
    final available = width - left;
    final compact = available < 575;
    final gap = SizedBox(
      width: available < 370
          ? 2
          : compact
          ? 4
          : 7,
    );
    final showFields = _inlineFields(width - sidebarWidth);
    final search = activeInput == _FileInput.search;
    final editing = activeInput != null && !showFields;
    final canBrowseImages = writable && rows.any(_isGalleryRow);
    final divider = Container(
      height: 18,
      width: 1,
      color: dark ? Colors.white24 : const Color(0xffd4d4d4),
    );
    final title = crumbs.isEmpty ? _homeLabel : crumbs.last;
    Widget transferButton(
      String label,
      String tooltip,
      Widget icon,
      VoidCallback? action,
    ) {
      final hint = _ui(context, tooltip);
      final enabled = busy || !writable ? null : action;
      if (available < (_english(context) ? 820 : 680) ||
          MediaQuery.textScalerOf(context).scale(12) > 15) {
        return IconButton(tooltip: hint, icon: icon, onPressed: enabled);
      }
      return Tooltip(
        message: hint,
        child: TextButton.icon(
          onPressed: enabled,
          icon: icon,
          label: _UiLabel(label),
          style: TextButton.styleFrom(
            foregroundColor: dark ? Colors.white : const Color(0xff18181a),
            textStyle: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 30),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
        ),
      );
    }

    final controls = Row(
      children: [
        if (!editing) ...[
          _group([
            _historyButton(-1),
            divider,
            _historyButton(1),
          ], compact: compact),
          // Leave the title between the control groups for window dragging.
          gap,
          _group([
            _viewButton(true, _FinderIcon.grid, '图标视图'),
            _viewButton(false, _FinderIcon.list, '列表视图'),
            if (width >= 510) ...[
              divider,
              IconButton(
                tooltip: _ui(context, '目录树'),
                icon: _FinderIcon.sidebar,
                onPressed: () =>
                    updateFiles(() => showTree = sidebarWidth == 0),
              ),
            ],
            if (canBrowseImages)
              IconButton(
                tooltip: _ui(context, '浏览图片'),
                icon: _FinderIcon.gallery,
                onPressed: busy ? null : browseImages,
              ),
          ], compact: compact),
          SizedBox(width: compact ? 6 : 11),
          Expanded(
            child: IgnorePointer(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 13 : 15,
                  fontWeight: FontWeight.w700,
                  fontFamily: defaultTargetPlatform == TargetPlatform.macOS
                      ? '.SF UI Text'
                      : null,
                  fontFamilyFallback:
                      defaultTargetPlatform == TargetPlatform.macOS
                      ? const ['sans-serif']
                      : null,
                  letterSpacing: 0,
                  color: dark ? Colors.white : const Color(0xff505054),
                ),
              ),
            ),
          ),
          gap,
        ],
        if (showFields || editing && !search)
          Expanded(
            child: _field(
              location,
              '转到目录',
              () => _browse(resolvePath(location.text)),
              focus: locationFocus,
              action: '转到目录',
            ),
          ),
        if (showFields || search) ...[
          if (showFields) gap,
          Expanded(child: _field(searchBase, '搜索路径，默认当前目录', searchFiles)),
          gap,
          Expanded(
            child: _field(
              query,
              '文件名，支持 * 和 ?',
              searchFiles,
              focus: queryFocus,
              action: '查找文件',
            ),
          ),
        ],
        if (editing)
          tool('关闭', Icons.close_rounded, () => _showInput(null))
        else ...[
          if (showFields) gap,
          if (width - sidebarWidth >= 460) ...[
            _group([_sortMenu(compact)], compact: compact),
            gap,
          ],
          _group([
            transferButton(
              '上传',
              '上传文件',
              _FinderIcon.upload,
              () => run(() => pickUpload(false)),
            ),
            transferButton(
              '下载所选',
              '下载所选',
              _FinderIcon.download,
              picked.isEmpty ? null : () => download(picked),
            ),
            if (!compact)
              IconButton(
                tooltip: _ui(context, '上传文件夹'),
                icon: const Icon(Icons.drive_folder_upload_outlined, size: 19),
                onPressed: busy || !writable
                    ? null
                    : () => run(() => pickUpload(true)),
              ),
            ?chrome?.trailing,
            _actions(eligible, sidebarWidth > 0),
          ], compact: compact),
          if (!showFields) ...[
            gap,
            _group([
              IconButton(
                tooltip: _ui(context, '查找文件'),
                icon: _FinderIcon.search,
                onPressed: busy ? null : () => _showInput(_FileInput.search),
              ),
            ], compact: compact),
          ],
        ],
      ],
    );

    return finderToolbarFrame(sidebarWidth, chrome, controls);
  }

  Widget _sortMenu(bool compact) {
    return MacMenuButton<_FileColumn>(
      tooltip: _ui(context, '排序'),
      entries: () => [
        for (final column in _FileColumn.values)
          MacMenuEntry.item(
            column.label,
            value: column,
            checked: sortColumn == column,
          ),
        const MacMenuEntry.divider(),
        MacMenuEntry.item(
          '升序',
          checked: sortAscending,
          onSelected: () => updateFiles(() => sortAscending = true),
        ),
        MacMenuEntry.item(
          '降序',
          checked: !sortAscending,
          onSelected: () => updateFiles(() => sortAscending = false),
        ),
      ],
      onSelected: (column) => updateFiles(() => sortColumn = column),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: SizedBox(
          width: compact ? 24 : 40,
          height: 30,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _FinderIcon.sort,
              if (!compact) const Icon(Icons.expand_more, size: 14),
            ],
          ),
        ),
      ),
    );
  }

  Widget _actions(List<Map<String, dynamic>> eligible, bool treeVisible) {
    final all = eligible.isNotEmpty && eligible.length == selected.length;
    return MacMenuButton<String>(
      tooltip: _ui(context, '文件管理操作'),
      enabled: !busy,
      entries: () => [
        MacMenuEntry.item(
          '新建目录',
          icon: Icons.create_new_folder_outlined,
          enabled: writable,
          onSelected: () => run(() => create(true)),
        ),
        MacMenuEntry.item(
          '新建文本',
          icon: Icons.note_add_outlined,
          enabled: writable,
          onSelected: () => run(() => create(false)),
        ),
        const MacMenuEntry.divider(),
        MacMenuEntry.item(
          '上传文件',
          icon: Icons.upload_file_outlined,
          enabled: writable,
          onSelected: () => run(() => pickUpload(false)),
        ),
        MacMenuEntry.item(
          '上传文件夹',
          icon: Icons.drive_folder_upload_outlined,
          enabled: writable,
          onSelected: () => run(() => pickUpload(true)),
        ),
        const MacMenuEntry.divider(),
        MacMenuEntry.item(
          all ? '取消全选' : '全选',
          enabled: writable && eligible.isNotEmpty,
          onSelected: () => selectAllFiles(!all),
        ),
        MacMenuEntry.item(
          '显示隐藏项',
          checked: hidden,
          onSelected: () => run(toggleHidden),
        ),
        if (!treeVisible) ...[
          const MacMenuEntry.divider(),
          MacMenuEntry.item(
            '本地文件',
            icon: Icons.folder_special_outlined,
            onSelected: openLocalBrowser,
          ),
          MacMenuEntry.item(
            '传输记录',
            icon: Icons.history,
            onSelected: () => run(records),
          ),
        ],
      ],
      child: const MouseRegion(
        cursor: SystemMouseCursors.click,
        child: SizedBox(
          width: 30,
          height: 30,
          child: Icon(Icons.more_horiz_rounded, size: 19),
        ),
      ),
    );
  }

  Widget finderFooter(
    double width,
    List<String> crumbs,
    List<Map<String, dynamic>> picked,
  ) {
    final en = _english(context);
    final style = TextStyle(
      fontSize: 11,
      letterSpacing: 0,
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .62),
    );
    final total = rows.length;
    return SizedBox(
      height: 30,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9),
        child: Row(
          children: [
            Expanded(
              child: _breadcrumbs(
                crumbs,
                width >= 540 && picked.length == 1 ? picked.single : null,
              ),
            ),
            const SizedBox(width: 8),
            if (!writable && !busy) ...[
              _UiLabel('只读', style: style),
              const SizedBox(width: 6),
            ],
            if (picked.isEmpty)
              Text(
                en ? '$total ${total == 1 ? 'item' : 'items'}' : '$total 个项目',
                style: style,
              )
            else ...[
              Text(
                en ? '${picked.length} selected' : '已选 ${picked.length} 项',
                style: style,
              ),
              tool(
                '删除所选',
                Icons.delete_outline,
                () => run(() => remove(picked)),
                danger: true,
              ),
              if (width >= 630 &&
                  !busy &&
                  picked.length == 1 &&
                  _isGalleryRow(picked.single))
                Text(en ? 'Space to preview' : '空格键快速预览', style: style),
            ],
            const SizedBox(width: 4),
            if (width < 460) _sortMenu(true),
            if (navigationPath.isNotEmpty)
              tool(
                '上一级',
                Icons.arrow_upward_rounded,
                openParent,
                navigation: true,
              ),
            if (activeInput != _FileInput.path && !_inlineFields(width))
              tool(
                '转到目录',
                Icons.drive_file_move_outline,
                () => _showInput(_FileInput.path),
              ),
            tool('刷新', Icons.refresh_rounded, () => openDirectory(path)),
          ],
        ),
      ),
    );
  }
}
