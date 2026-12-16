part of 'main.dart';

enum _FileInput { path, search }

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

  Widget _breadcrumbs(List<String> crumbs) => Align(
    alignment: Alignment.centerLeft,
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      reverse: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i <= crumbs.length; i++) ...[
            if (i > 0)
              Icon(
                Icons.chevron_right,
                size: 13,
                color: Theme.of(context).hintColor,
              ),
            TextButton(
              onPressed: canNavigate
                  ? () => openDirectory(crumbs.take(i).join('/'))
                  : null,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 5),
                foregroundColor: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: .72),
                textStyle: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontSize: 11.5,
                  letterSpacing: 0,
                  fontWeight: FontWeight.w500,
                ),
              ),
              child: Text(
                i == 0
                    ? (home == '主目录' ? _ui(context, home) : home)
                    : crumbs[i - 1],
              ),
            ),
          ],
        ],
      ),
    ),
  );

  Widget _viewSwitcher() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    Widget segment(bool grid, IconData icon, String label) {
      final current = grid == iconView;
      return Semantics(
        selected: current,
        child: Material(
          color: current
              ? (dark ? const Color(0xff56565a) : Colors.white)
              : Colors.transparent,
          elevation: current ? 1 : 0,
          shadowColor: Colors.black26,
          borderRadius: BorderRadius.circular(5),
          child: IconButton(
            tooltip: _ui(context, label),
            onPressed: () => updateFiles(() => iconView = grid),
            icon: Icon(icon, size: 16),
            color: Theme.of(context).colorScheme.onSurface
                .withValues(alpha: current ? .85 : .55),
            style: IconButton.styleFrom(
              fixedSize: const Size(32, 24),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: EdgeInsets.zero,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(5),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: dark ? const Color(0xff38383c) : const Color(0xfff5f5f7),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          segment(true, Icons.grid_on_rounded, '图标视图'),
          segment(false, Icons.format_list_bulleted_rounded, '列表视图'),
        ],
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

  Widget finderToolbar(double width, List<String> crumbs) {
    final wide = showFileColumns(width);
    final editing = !wide && activeInput != null;
    final search = activeInput == _FileInput.search;
    return SizedBox(
      height: 47,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13),
        child: Row(
          children: [
            if (!editing) Expanded(flex: 4, child: _breadcrumbs(crumbs)),
            if (wide || editing && !search)
              Expanded(
                flex: 3,
                child: _field(
                  location,
                  '转到目录',
                  () => _browse(resolvePath(location.text)),
                  focus: locationFocus,
                  action: '转到目录',
                ),
              ),
            if (wide || search) ...[
              if (wide) const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: _field(searchBase, '搜索路径，默认当前目录', searchFiles),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 4,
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
              if (!wide) ...[
                tool(
                  '转到目录',
                  Icons.drive_file_move_outline,
                  () => _showInput(_FileInput.path),
                ),
                tool(
                  '查找文件',
                  Icons.search_rounded,
                  () => _showInput(_FileInput.search),
                ),
              ],
              const SizedBox(width: 8),
              if (writable && rows.any(_isGalleryRow))
                tool('浏览图片', Icons.photo_library_outlined, browseImages),
              _viewSwitcher(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _menuIcon(IconData icon) => MouseRegion(
    cursor: SystemMouseCursors.click,
    child: SizedBox.square(
      dimension: 30,
      child: Icon(
        icon,
        size: 17,
        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .66),
      ),
    ),
  );

  Widget _sortMenu() {
    const labels = ['名称', '大小', '读写权限', '修改时间'];
    return MacMenuButton<int>(
      tooltip: _ui(context, '排序'),
      entries: () => [
        for (var i = 0; i < labels.length; i++)
          MacMenuEntry.item(labels[i], value: i, checked: sortColumn == i),
        const MacMenuEntry.divider(),
        MacMenuEntry.item('升序', value: 4, checked: sortAscending),
        MacMenuEntry.item('降序', value: 5, checked: !sortAscending),
      ],
      onSelected: (value) => updateFiles(() {
        if (value < labels.length) {
          sortColumn = value;
        } else {
          sortAscending = value == 4;
        }
      }),
      child: _menuIcon(Icons.sort_rounded),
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
      child: _menuIcon(Icons.more_horiz_rounded),
    );
  }

  Widget finderFooter(
    double width,
    List<Map<String, dynamic>> picked,
    List<Map<String, dynamic>> eligible,
    bool treeVisible,
  ) {
    final en = _english(context);
    final style = TextStyle(
      fontSize: 11,
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: .68),
    );
    final total = rows.length;
    final canToggleTree = treeVisible || width >= 510;
    return SizedBox(
      height: 36,
      child: Padding(
        padding: const EdgeInsets.only(left: 17, right: 11),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  if (picked.isEmpty || width >= 515) ...[
                    Flexible(
                      child: Text(
                        en
                            ? '$total ${total == 1 ? 'item' : 'items'}'
                            : '$total 个项目',
                        style: style,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
                  if (!writable && !busy) _UiLabel('只读', style: style),
                  if (picked.isNotEmpty) ...[
                    Text(
                      en
                          ? '${picked.length} selected'
                          : '已选 ${picked.length} 项',
                      style: style,
                    ),
                    const SizedBox(width: 6),
                    tool(
                      '下载所选',
                      Icons.download_outlined,
                      () => download(picked),
                    ),
                    tool(
                      '删除所选',
                      Icons.delete_outline,
                      () => run(() => remove(picked)),
                      danger: true,
                    ),
                    if (width >= 630 &&
                        !busy &&
                        relative != null &&
                        picked.length == 1 &&
                        _isGalleryRow(picked.single))
                      Flexible(
                        child: Text(
                          en ? 'Space to preview' : '空格键快速预览',
                          style: style,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ],
              ),
            ),
            if (canToggleTree)
              tool(
                '目录树',
                Icons.vertical_split_outlined,
                () => updateFiles(() => showTree = !treeVisible),
              ),
            if (navigationPath.isNotEmpty && (width >= 385 || picked.isEmpty))
              tool(
                '上一级',
                Icons.arrow_upward_rounded,
                openParent,
                navigation: true,
              ),
            tool('刷新', Icons.refresh_rounded, () => openDirectory(path)),
            if (showFileColumns(width))
              tool(
                '上传文件夹',
                Icons.drive_folder_upload_outlined,
                writable ? () => run(() => pickUpload(true)) : null,
              ),
            if (iconView || !showFileColumns(width)) _sortMenu(),
            _actions(eligible, treeVisible),
          ],
        ),
      ),
    );
  }
}
