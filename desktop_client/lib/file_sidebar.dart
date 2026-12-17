part of 'main.dart';

extension _FinderSidebar on _FilesPanelState {
  Widget finderSidebar() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? const Color(0xffadadb3) : const Color(0xff818185);
    final root = workspace;

    Widget heading(String text, {Widget? action}) => Padding(
      padding: const EdgeInsets.only(top: 10, left: 6),
      child: SizedBox(
        height: 24,
        child: Row(
          children: [
            Expanded(
              child: _UiLabel(
                text,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0,
                  color: muted,
                ),
              ),
            ),
            if (action != null)
              IconTheme.merge(
                data: IconThemeData(color: muted),
                child: action,
              ),
          ],
        ),
      ),
    );

    Widget shortcut(
      String label,
      IconData icon,
      VoidCallback onTap, {
      String? directory,
    }) {
      final row = _sidebarRow(
        _ui(context, label),
        icon,
        onTap,
        active: directory == navigationPath,
        navigation: directory != null,
      );
      return directory == null ? row : dropRow(directory, row);
    }

    return Material(
      color: dark ? const Color(0xff29292c) : const Color(0xffeeeeee),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(9, 0, 9, 12),
        children: [
          shortcut('传输记录', Icons.history_rounded, () => run(records)),
          shortcut('本地文件', Icons.desktop_mac_outlined, openLocalBrowser),
          heading('个人收藏'),
          shortcut(
            '全部文件',
            Icons.folder_outlined,
            () => openDirectory(''),
            directory: '',
          ),
          if (root != null && root.isNotEmpty)
            shortcut(
              '工作目录',
              Icons.work_outline_rounded,
              () => openDirectory(root),
              directory: root,
            ),
          heading(
            '位置',
            action: treeAction('刷新目录树', Icons.refresh, refreshDirectoryTree),
          ),
          ...finderBranch('', home, 0),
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

  List<Widget> finderBranch(String dir, String label, int depth) {
    final open = expanded.contains(dir);
    final parent = dir.contains('/')
        ? dir.substring(0, dir.lastIndexOf('/'))
        : '';
    final node = _sidebarRow(
      dir.isEmpty && label == '主目录' ? _ui(context, label) : label,
      dir.isEmpty
          ? Icons.home_outlined
          : open
          ? Icons.folder_open_outlined
          : Icons.folder_outlined,
      () => openDirectory(dir),
      // 根目录和工作目录在上方快捷入口高亮。
      active: dir == navigationPath && dir.isNotEmpty && dir != workspace,
      navigation: true,
      depth: depth,
      disclosure: treeAction(
        open ? '折叠' : '展开',
        open ? Icons.expand_more : Icons.chevron_right,
        () async {
          if (open) {
            updateFiles(() => expanded.remove(dir));
          } else {
            final list = await entries(dir, browse: true);
            check();
            updateFiles(() {
              expanded.add(dir);
              tree[dir] = list;
            });
          }
        },
      ),
    );
    return [
      dropRow(
        dir,
        node,
        entry: dir.isEmpty ? null : {'name': label, 'kind': 'dir'},
        sourceDir: parent,
      ),
      if (open)
        for (final row in tree[dir] ?? [])
          if (row['kind'] == 'dir')
            ...finderBranch(join(dir, row['name']), row['name'], depth + 1),
    ];
  }
}
