part of 'main.dart';

class DockerPanel extends StatefulWidget {
  const DockerPanel({super.key, required this.api, required this.notify});
  final ServerApi api;
  final ValueChanged<String> notify;
  @override
  State<DockerPanel> createState() => _DockerPanelState();
}

class _DockerPanelState extends State<DockerPanel> {
  bool images = false, busy = false;
  bool dragOver = false;
  String note = '';
  _ServiceProblem? problem;
  DateTime? updated;
  final search = TextEditingController(), selected = <String>{};
  List<_Json> rows = [];
  int page = 0, sort = 0;
  @override
  void initState() {
    super.initState();
    run(refresh);
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  bool removable(_Json r) =>
      images || ['exited', 'created', 'dead'].contains(r['State']);
  String name(_Json r) =>
      images ? "${r['Repository']}:${r['Tag']}" : "${r['Names']}";
  Future<void> run(Future<void> Function() job) async {
    if (busy) return;
    setState(() {
      busy = true;
      note = '';
    });
    try {
      await job();
    } catch (e) {
      if (mounted) setState(() => note = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<dynamic> docker(String action, {String id = '', String path = ''}) =>
      widget.api.call({
        'op': 'docker',
        'action': action,
        'id': id,
        'path': path,
      });
  Future<void> refresh() async {
    try {
      final data = await docker(images ? 'images' : 'containers');
      if (!mounted) return;
      if (data case {'issue': String code}) {
        showProblem(_ServiceProblem(code, data['detail'] as String?));
        return;
      }
      setState(() {
        problem = null;
        rows = (data as List).cast<_Json>();
        updated = DateTime.now();
        selected.retainAll(rows.where(removable).map((r) => r['ID'] as String));
      });
    } catch (e) {
      if (mounted) {
        showProblem(_ServiceProblem.failed(e));
      }
    }
  }

  void showProblem(_ServiceProblem value) {
    setState(() {
      problem = value;
      rows = [];
      updated = null;
      selected.clear();
    });
  }

  Future<bool> confirm(String title, String body) async =>
      await showMacDialog<bool>(
        context: context,
        builder: (ctx) => MacDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(body)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const _UiLabel('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const _UiLabel('确定'),
            ),
          ],
        ),
      ) ??
      false;
  Future<String?> archivePath(bool exporting) async {
    String path = '';
    return showMacDialog<String>(
      context: context,
      builder: (ctx) => MacDialog(
        title: _UiLabel(exporting ? '导出镜像到服务器' : '从服务器导入镜像'),
        content: TextField(
          autofocus: true,
          onChanged: (s) => path = s.trim(),
          decoration: InputDecoration(
            labelText: _ui(context, '工作目录内的 tar 文件路径'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, path),
            child: const _UiLabel('确定'),
          ),
        ],
      ),
    );
  }

  static const actions = {
    'load': '导入',
    'save': '导出',
    'start': '启动',
    'stop': '停止',
    'restart': '重启',
    'remove': '删除',
    'remove_image': '删除',
  };
  Future<void> act(String action, [_Json? row]) async {
    final english = _english(context);
    final label = _ui(context, actions[action]!);
    String path = '';
    if (action == 'load' || action == 'save') {
      path = await archivePath(action == 'save') ?? '';
      if (path.isEmpty) return;
    } else if (!await confirm(
      english
          ? "$label ${images ? 'image' : 'container'}?"
          : "$label${images ? '镜像' : '容器'}？",
      name(row!),
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => note = english ? '$label…' : '正在$label…');
    await docker(action, id: row?['ID'] ?? '', path: path);
    if (!mounted) return;
    setState(() => note = english ? '$label completed' : '$label完成');
    await refresh();
  }

  Future<void> bulk() async {
    final english = _english(context);
    final targets = {
      for (final r in rows.where(removable))
        if (selected.contains(r['ID'])) r['ID'] as String: r,
    };
    if (!await confirm(
      english
          ? 'Delete selected items (${targets.length})?'
          : '删除选中的 ${targets.length} 项？',
      targets.values.map(name).join('\n'),
    )) {
      return;
    }
    final errors = <String>[];
    var count = 0;
    for (final entry in targets.entries) {
      if (!mounted) return;
      try {
        await docker(images ? 'remove_image' : 'remove', id: entry.key);
        selected.remove(entry.key);
        count++;
      } catch (e) {
        errors.add('${name(entry.value)}：$e');
      }
    }
    if (mounted) {
      final summary = english ? 'Items deleted: $count' : '已删除 $count 项';
      setState(() => note = [summary, ...errors].join('\n'));
      await refresh();
    }
  }

  Future<void> importLocal(Iterable<String> paths) async {
    final api = widget.api, reports = <String>[];
    for (final path in paths) {
      if (!mounted) break;
      String? staging;
      final file = File(path), name = file.uri.pathSegments.last;
      try {
        if (await FileSystemEntity.type(path) != FileSystemEntityType.file) {
          throw StateError('请选择镜像归档文件');
        }
        final total = await file.length();
        if (total <= 0 || total > 10 * 1024 * 1024 * 1024) {
          throw StateError('镜像归档应为非空且不超过 10 GiB 的文件');
        }
        final token = List.generate(
          32,
          (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        final folder = '.image-import-$token';
        await api.call({'op': 'mkdir', 'path': folder});
        staging = folder;
        final archive = '$folder/image.tar',
            transfer = _FileTransfer(api, {
              'direction': 'upload',
              'path': '$folder/image.tar',
              'id': token,
              'total': total,
            });
        final handle = await file.open();
        try {
          final timer = Stopwatch()..start();
          var offset = 0;
          while (offset < total) {
            if (!mounted) throw StateError('已取消');
            final data = await handle.read(
              min(4 * 1024 * 1024, total - offset),
            );
            if (data.isEmpty ||
                await transfer.upload(offset, body: data) !=
                    offset + data.length) {
              throw StateError('镜像上传长度不匹配');
            }
            offset += data.length;
            if (mounted) {
              setState(
                () => note =
                    '上传 $name · ${(offset * 100 / total).toStringAsFixed(1)}% · ${_formatSize(offset * 1000 ~/ max(1, timer.elapsedMilliseconds))}/s',
              );
            }
          }
        } finally {
          await handle.close();
        }
        if (!mounted) throw StateError('已取消');
        setState(() => note = '正在导入 $name…');
        final result = await docker('load', path: archive);
        reports.add('$name · $result');
      } catch (e) {
        reports.add('$name · $e');
      } finally {
        if (staging != null) {
          try {
            await api.call({
              'op': 'delete',
              'path': staging,
              'recursive': true,
            });
          } catch (e) {
            reports.add('临时目录 $staging 清理失败：$e');
          }
        }
      }
    }
    if (mounted) {
      setState(() => note = reports.join('\n'));
      await refresh();
    }
  }

  String imageField(dynamic value, String fallback) =>
      value == null || value == '' || value == '<none>'
      ? fallback
      : value.toString();

  Future<void> chooseArchives() async {
    final picked = await FilePicker.pickFiles();
    if (picked.isNotEmpty) {
      await importLocal(picked.map((f) => f.path).whereType<String>());
    }
  }

  int rank(_Json row) {
    final index = [
      'running',
      'restarting',
      'paused',
      'created',
      'removing',
      'exited',
      'dead',
    ].indexOf(row['State']);
    return index < 0 ? 7 : index;
  }

  void switchList(bool showImages) {
    if (images == showImages || busy) return;
    setState(() {
      images = showImages;
      search.clear();
      selected.clear();
      rows = [];
      updated = null;
      dragOver = false;
      page = 0;
    });
    run(refresh);
  }

  Widget toolbar(BuildContext context, double width) {
    final colors = Theme.of(context).colorScheme;
    final english = _english(context);
    final count = selected.length;
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Row(
        children: [
          IgnorePointer(
            ignoring: busy,
            child: _SettingsSegments<bool>(
              choices: const {false: '容器', true: '镜像'},
              value: images,
              onChanged: switchList,
            ),
          ),
          SizedBox(
            height: 16,
            child: VerticalDivider(width: 18, color: colors.outlineVariant),
          ),
          IconButton(
            tooltip: english ? 'Delete selected ($count)' : '删除所选（$count）',
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            onPressed: busy || count == 0 ? null : () => run(bulk),
          ),
          if (count > 0 && width >= 620)
            Text(
              english ? '$count selected' : '已选 $count 项',
              style: TextStyle(fontSize: 12, color: colors.primary),
            ),
          const SizedBox(width: 6),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 248),
                child: _MacPanelSearch(
                  controller: search,
                  hint: width < 540
                      ? '搜索'
                      : images
                      ? '搜索仓库、标签或 ID'
                      : '搜索容器、镜像或端口',
                  onChanged: () => setState(() {
                    page = 0;
                    selected.clear();
                  }),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _MacPanelAction(
            '刷新',
            Icons.refresh_rounded,
            iconOnly: true,
            onPressed: busy ? null : () => run(refresh),
          ),
        ],
      ),
    );
  }

  Widget importBar(BuildContext context, double width) {
    final colors = Theme.of(context).colorScheme;
    final english = _english(context);
    final hint = _ui(context, '上传后自动导入 Docker，单文件上限 10 GiB');
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      color: dragOver ? colors.primary.withValues(alpha: .11) : null,
      child: Row(
        children: [
          Icon(
            Icons.drive_folder_upload_outlined,
            size: 20,
            color: colors.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: hint,
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      _ui(context, dragOver ? '松开以导入镜像' : '拖入镜像归档文件'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: dragOver ? colors.primary : colors.onSurface,
                      ),
                    ),
                  ),
                  if (width >= (english ? 900 : 720)) ...[
                    const SizedBox(width: 12),
                    Text(
                      hint,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          _MacPanelAction(
            '从服务器路径导入',
            Icons.dns_outlined,
            iconOnly: width < (english ? 610 : 460),
            onPressed: busy ? null : () => run(() => act('load')),
          ),
          const SizedBox(width: 6),
          _MacPanelAction(
            '选择文件',
            Icons.folder_open_rounded,
            primary: true,
            iconOnly: width < (english ? 450 : 340),
            onPressed: busy ? null : () => run(chooseArchives),
          ),
        ],
      ),
    );
  }

  Widget result(BuildContext context, double height) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      color: colors.surfaceContainerLow,
      padding: const EdgeInsets.fromLTRB(14, 3, 8, 3),
      child: Row(
        children: [
          Expanded(
            child: _CopyableText(
              note,
              maxHeight: min(88, height * .13),
              style: const TextStyle(fontSize: 12),
            ),
          ),
          if (!busy)
            IconButton(
              tooltip: _ui(context, '关闭结果'),
              onPressed: () => setState(() => note = ''),
              icon: const Icon(Icons.close_rounded, size: 16),
            ),
        ],
      ),
    );
  }

  Widget footer(
    BuildContext context,
    double width,
    int count,
    int current,
    int pages,
  ) {
    final colors = Theme.of(context).colorScheme;
    final english = _english(context);
    final stamp = updated
        ?.toLocal()
        .toString()
        .split(' ')
        .last
        .split('.')
        .first;
    final summary = english
        ? "$count ${images ? 'image' : 'container'}${count == 1 ? '' : 's'}"
        : "$count 个${images ? '镜像' : '容器'}";
    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: colors.outlineVariant)),
      ),
      child: DefaultTextStyle.merge(
        style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        child: Row(
          children: [
            Expanded(
              child: Text(
                selected.isNotEmpty && width < 620
                    ? (english
                          ? '${selected.length} selected'
                          : '已选 ${selected.length} 项')
                    : summary,
              ),
            ),
            if (stamp != null && (pages == 1 || width >= 560))
              Text(english ? 'Updated $stamp' : '更新于 $stamp'),
            if (pages > 1) ...[
              const SizedBox(width: 8),
              IconButton(
                tooltip: _ui(context, '上一页'),
                onPressed: current == 0
                    ? null
                    : () => setState(() => page = current - 1),
                icon: const Icon(Icons.chevron_left, size: 17),
              ),
              Text('${current + 1} / $pages'),
              IconButton(
                tooltip: _ui(context, '下一页'),
                onPressed: current + 1 >= pages
                    ? null
                    : () => setState(() => page = current + 1),
                icon: const Icon(Icons.chevron_right, size: 17),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget checkBox(BuildContext context, bool? checked, VoidCallback? toggle) {
    final colors = Theme.of(context).colorScheme;
    return Transform.scale(
      scale: .82,
      child: Checkbox(
        value: checked,
        tristate: checked == null,
        activeColor: colors.primary,
        checkColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        side: BorderSide(
          color: colors.onSurface.withValues(alpha: toggle == null ? .13 : .34),
          width: 1.3,
        ),
        onChanged: toggle == null || busy ? null : (_) => setState(toggle),
      ),
    );
  }

  // Keep both lines in the same column when the window is too narrow
  // for four columns. The action buttons stay pinned to the right.
  Widget line(
    BuildContext context,
    bool compact, {
    required Widget checkbox,
    required List<Widget> values,
    required Widget buttons,
    int? index,
    bool checked = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final header = index == null;
    final weights = compact
        ? const [54, 46]
        : images
        ? const [39, 24, 22, 15]
        : const [28, 27, 23, 22];
    return Container(
      height: header
          ? 30
          : compact
          ? 50
          : 44,
      margin: EdgeInsets.symmetric(horizontal: header ? 0 : 8),
      padding: EdgeInsets.symmetric(horizontal: header ? 12 : 4),
      decoration: BoxDecoration(
        color: header
            ? colors.surfaceContainerLow
            : checked
            ? colors.primary.withValues(alpha: .12)
            : index.isOdd
            ? colors.surfaceContainerLow
            : null,
        borderRadius: header ? null : BorderRadius.circular(6),
        border: header
            ? Border.symmetric(
                horizontal: BorderSide(color: colors.outlineVariant, width: .5),
              )
            : null,
      ),
      child: Row(
        children: [
          SizedBox(width: 26, child: checkbox),
          const SizedBox(width: 8),
          for (var i = 0; i < values.length; i++)
            Expanded(
              flex: weights[i],
              child: Padding(
                padding: const EdgeInsets.only(right: 10),
                child: values[i],
              ),
            ),
          SizedBox(
            width: 64,
            child: Align(alignment: Alignment.center, child: buttons),
          ),
        ],
      ),
    );
  }

  Widget header(BuildContext context, bool compact, Set<String> ids) {
    final colors = Theme.of(context).colorScheme;
    final all = ids.isNotEmpty && ids.every(selected.contains);
    final partial = !all && ids.any(selected.contains);
    final style = TextStyle(
      fontSize: 12,
      fontWeight: FontWeight.w500,
      color: colors.onSurfaceVariant,
    );
    final arrow = sort == 1
        ? '↑'
        : sort == -1
        ? '↓'
        : '↕';
    Widget heading(String title, [String? detail]) => Text(
      compact && detail != null
          ? '${_ui(context, title)} / ${_ui(context, detail)}'
          : _ui(context, title),
      style: style,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return line(
      context,
      compact,
      checkbox: checkBox(
        context,
        partial ? null : all,
        ids.isEmpty
            ? null
            : () {
                if (all) {
                  selected.removeAll(ids);
                } else {
                  selected.addAll(ids);
                }
              },
      ),
      values: [
        heading(images ? '仓库' : '名称', images ? '标签' : '镜像'),
        if (!compact) heading(images ? '标签' : '镜像名称'),
        if (images)
          heading('镜像 ID', '大小')
        else
          Row(
            children: [
              TextButton(
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => setState(() {
                  sort = sort == 1 ? -1 : 1;
                  page = 0;
                }),
                child: Text(
                  "${_ui(context, '状态')} $arrow",
                  style: style.copyWith(color: colors.primary),
                ),
              ),
              if (compact)
                Flexible(
                  child: Text(
                    " / ${_ui(context, '端口')}",
                    style: style,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
        if (!compact) heading(images ? '大小' : '端口'),
      ],
      buttons: heading('操作'),
    );
  }

  Widget commands(BuildContext context, _Json row) {
    final available = images
        ? ['save', 'remove_image']
        : row['State'] == 'running'
        ? ['stop', 'restart']
        : ['start', if (removable(row)) 'remove'];
    const icons = {
      'save': Icons.file_download_outlined,
      'remove_image': Icons.delete_outline_rounded,
      'start': Icons.play_arrow_rounded,
      'stop': Icons.stop_rounded,
      'restart': Icons.restart_alt_rounded,
      'remove': Icons.delete_outline_rounded,
    };
    return Row(
      children: [
        for (final command in available)
          IconButton(
            tooltip: _ui(context, actions[command]!),
            icon: Icon(icons[command], size: 18),
            onPressed: busy ? null : () => run(() => act(command, row)),
          ),
      ],
    );
  }

  Widget item(BuildContext context, _Json row, int index, bool compact) {
    final colors = Theme.of(context).colorScheme;
    final checked = selected.contains(row['ID']);
    final id = row['ID'] as String;
    final status = '${row['Status'] ?? row['State'] ?? ''}';
    final statusColor = status.contains('(unhealthy)')
        ? const Color(0xffff453a)
        : switch (row['State']) {
            'running' => const Color(0xff30b855),
            'paused' || 'restarting' => const Color(0xffff9f0a),
            'dead' => const Color(0xffff453a),
            _ => const Color(0xff98989d),
          };
    Widget cell(dynamic value, {bool title = false}) {
      final text = value == null || value == '' ? '—' : value.toString();
      return Tooltip(
        message: text,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: title ? colors.onSurface : colors.onSurfaceVariant,
            fontSize: title ? 13 : 12,
            fontWeight: title ? FontWeight.w500 : FontWeight.normal,
          ),
        ),
      );
    }

    Widget pair(Widget first, Widget second) => Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [first, second],
    );
    final title = cell(
      images ? imageField(row['Repository'], _ui(context, '未命名镜像')) : name(row),
      title: true,
    );
    final source = cell(
      images ? imageField(row['Tag'], _ui(context, '无标签')) : row['Image'],
    );
    final identifier = images
        ? cell(id)
        : Row(
            children: [
              Icon(Icons.circle, size: 8, color: statusColor),
              const SizedBox(width: 6),
              Expanded(child: cell(status)),
            ],
          );
    final detail = cell(row[images ? 'Size' : 'Ports']);
    return line(
      context,
      compact,
      index: index,
      checked: checked,
      checkbox: checkBox(
        context,
        checked,
        !removable(row)
            ? null
            : () {
                if (checked) {
                  selected.remove(id);
                } else {
                  selected.add(id);
                }
              },
      ),
      values: [
        Row(
          children: [
            Icon(
              images ? Icons.layers_rounded : Icons.view_in_ar_rounded,
              color: colors.primary,
              size: 19,
            ),
            const SizedBox(width: 8),
            Expanded(child: compact ? pair(title, source) : title),
          ],
        ),
        if (!compact) source,
        compact ? pair(identifier, detail) : identifier,
        if (!compact) detail,
      ],
      buttons: commands(context, row),
    );
  }

  Widget layout(BuildContext context, BoxConstraints bounds) {
    if (problem != null) {
      return Column(
        children: [
          toolbar(context, bounds.maxWidth),
          if (busy) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: problem!.view(
              context,
              widget.api,
              busy ? null : () => run(refresh),
            ),
          ),
        ],
      );
    }
    final query = search.text.trim().toLowerCase();
    final fields = images
        ? ['Repository', 'Tag', 'ID']
        : ['Names', 'Image', 'Status', 'Ports', 'ID'];
    final filtered = rows
        .where(
          (r) => fields.any(
            (f) => (r[f] ?? '').toString().toLowerCase().contains(query),
          ),
        )
        .toList();
    if (!images && sort != 0) {
      filtered.sort((a, b) {
        final d = (rank(a) - rank(b)) * sort;
        return d != 0 ? d : name(a).compareTo(name(b));
      });
    }
    final pages = max(1, (filtered.length / 50).ceil()),
        current = min(page, pages - 1),
        visible = filtered.skip(current * 50).take(50).toList(),
        ids = visible.where(removable).map((r) => r['ID'] as String).toSet();
    final compact = bounds.maxWidth < 740;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        toolbar(context, bounds.maxWidth),
        if (images) importBar(context, bounds.maxWidth),
        if (busy) const LinearProgressIndicator(minHeight: 2),
        if (note.isNotEmpty) result(context, bounds.maxHeight),
        header(context, compact, ids),
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    _ui(
                      context,
                      busy
                          ? '正在读取…'
                          : query.isNotEmpty
                          ? '没有匹配项'
                          : '暂无资源',
                    ),
                    style: TextStyle(
                      fontSize: 13,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              : ListView.builder(
                  key: ValueKey((images, query, sort, current)),
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  itemCount: visible.length,
                  itemBuilder: (_, i) => item(context, visible[i], i, compact),
                ),
        ),
        footer(context, bounds.maxWidth, filtered.length, current, pages),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return DropTarget(
      enable: images && !busy && problem == null,
      onDragEntered: (_) => setState(() => dragOver = true),
      onDragExited: (_) => setState(() => dragOver = false),
      onDragDone: (event) {
        final hit = HitTestResult();
        WidgetsBinding.instance.hitTestInView(
          hit,
          event.globalPosition,
          View.of(context).viewId,
        );
        if (!hit.path.any(
          (e) =>
              e.target is RenderMetaData &&
              identical((e.target as RenderMetaData).metaData, this),
        )) {
          return;
        }
        if (!images ||
            busy ||
            event.files.isEmpty ||
            ModalRoute.of(context)?.isCurrent == false) {
          return;
        }
        run(() => _withDroppedFiles(event, importLocal));
      },
      child: MetaData(
        metaData: this,
        behavior: HitTestBehavior.opaque,
        child: _MacPanelBody(child: LayoutBuilder(builder: layout)),
      ),
    );
  }
}
