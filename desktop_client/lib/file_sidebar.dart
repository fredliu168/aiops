part of 'main.dart';

extension _FinderSidebar on _FilesPanelState {
  Widget finderSidebar() {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final muted = dark ? const Color(0xffadadb3) : const Color(0xff73737a);
    final root = workspace;

    Widget heading(String text, {Widget? action}) => SizedBox(
      height: 34,
      child: Row(
        children: [
          const SizedBox(width: 10),
          Expanded(
            child: _UiLabel(
              text,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w500,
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
    );

    Widget shortcut(
      String label,
      Widget icon,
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
      color: dark ? const Color(0xff29292c) : const Color(0xffededf0),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        children: [
          heading('个人收藏'),
          shortcut(
            '全部文件',
            entryIcon(home, 'dir'),
            () => openDirectory(''),
            directory: '',
          ),
          if (root != null && root.isNotEmpty)
            shortcut(
              '工作目录',
              const Icon(
                Icons.work_rounded,
                size: 20,
                color: Color(0xff9b82dc),
              ),
              () => openDirectory(root),
              directory: root,
            ),
          shortcut(
            '本地文件',
            Image.asset('assets/macos-icons/files.png', width: 24, height: 24),
            openLocalBrowser,
          ),
          shortcut(
            '传输记录',
            const Icon(
              Icons.history_rounded,
              size: 21,
              color: Color(0xffd69726),
            ),
            () => run(records),
          ),
          const SizedBox(height: 16),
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
    Widget icon,
    VoidCallback onTap, {
    required bool active,
    bool navigation = false,
    Widget? disclosure,
    int depth = 0,
  }) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(7);
    return Ink(
      height: 36,
      decoration: BoxDecoration(
        borderRadius: radius,
        color: active
            ? (dark ? const Color(0xff424246) : const Color(0xffdfdfe3))
            : null,
      ),
      child: InkWell(
        onTap: busy && !(navigation && canNavigate) ? null : onTap,
        borderRadius: radius,
        child: Row(
          children: [
            if (disclosure == null)
              const SizedBox(width: 10)
            else ...[
              SizedBox(width: min(depth, 6) * 9.0),
              SizedBox(width: 18, child: disclosure),
            ],
            SizedBox(width: disclosure == null ? 24 : 20, child: icon),
            const SizedBox(width: 5),
            Expanded(
              child: Tooltip(
                message: label,
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: dark
                        ? const Color(0xffececf0)
                        : const Color(0xff26262c),
                    fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 5),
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
      label,
      dir.isEmpty
          ? Image.asset('assets/macos-icons/servers.png', width: 20, height: 20)
          : entryIcon(label, 'dir', size: 20),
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
