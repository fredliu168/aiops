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

  bool hostManaged = false;

  Future<dynamic> docker(
    String action, {
    String id = '',
    String path = '',
  }) async {
    if (hostManaged &&
        [
          'start',
          'stop',
          'restart',
          'remove',
          'remove_image',
        ].contains(action)) {
      final operation = <String, Object?>{'action': 'docker_$action', 'id': id};
      final approval = await confirmAdministratorOperation(
        context,
        widget.api,
        operation,
      );
      if (approval == null) throw StateError('操作已取消');
      return widget.api.executeAdministratorOperation(
        operation,
        approval['approval'] as String,
      );
    }
    if (action == 'containers' || action == 'images') {
      try {
        final result = await widget.api.call({
          'op': 'hostread',
          'operation': {'action': 'docker_$action'},
        });
        if (result is! List) throw const FormatException('宿主机容器列表格式无效');
        hostManaged = true;
        return result;
      } catch (_) {
        // Existing installations can manage their local Docker directly.
      }
    }
    return widget.api.call({
      'op': 'docker',
      'action': action,
      'id': id,
      'path': path,
    });
  }

  Future<void> refresh() async {
    final data = (await docker(images ? 'images' : 'containers') as List)
        .cast<_Json>();
    if (mounted) {
      setState(() {
        rows = data;
        updated = DateTime.now();
        selected.retainAll(rows.where(removable).map((r) => r['ID'] as String));
      });
    }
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
        title: Text(exporting ? '导出镜像到服务器' : '从服务器导入镜像'),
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
    String path = '';
    if (action == 'load' || action == 'save') {
      path = await archivePath(action == 'save') ?? '';
      if (path.isEmpty) return;
    } else if (!await confirm('${actions[action]}容器或镜像？', name(row!))) {
      return;
    }
    if (!mounted) return;
    setState(() => note = '正在${actions[action]}…');
    await docker(action, id: row?['ID'] ?? '', path: path);
    if (!mounted) return;
    setState(() => note = '${actions[action]}完成');
    await refresh();
  }

  Future<void> bulk() async {
    final targets = {
      for (final r in rows.where(removable))
        if (selected.contains(r['ID'])) r['ID'] as String: r,
    };
    if (!await confirm(
      '删除选中的 ${targets.length} 项？',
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
      setState(() => note = ['已删除 $count 项', ...errors].join('\n'));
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

  @override
  Widget build(BuildContext context) {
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
    final tabs = SegmentedButton<bool>(
      showSelectedIcon: false,
      style: SegmentedButton.styleFrom(
        selectedForegroundColor: brandBlue,
        selectedBackgroundColor: paleBlue,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      ),
      segments: const [
        ButtonSegment(value: false, label: _UiLabel('容器')),
        ButtonSegment(value: true, label: _UiLabel('镜像')),
      ],
      selected: {images},
      onSelectionChanged: busy
          ? null
          : (s) => run(() async {
              images = s.first;
              search.clear();
              selected.clear();
              rows = [];
              updated = null;
              page = 0;
              await refresh();
            }),
    );
    final filter = TextField(
      controller: search,
      decoration: InputDecoration(
        hintText: _ui(context, '搜索名称、标签或 ID'),
        isDense: true,
        border: OutlineInputBorder(),
        prefixIcon: Icon(Icons.search, size: 17),
        prefixIconConstraints: BoxConstraints(minWidth: 36),
        contentPadding: EdgeInsets.symmetric(vertical: 10),
      ),
      onChanged: (_) => setState(() {
        page = 0;
        selected.clear();
      }),
    );
    final controls = Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        tabs,
        const SizedBox(height: 22, child: VerticalDivider(width: 1)),
        IconButton(
          tooltip: '删除所选（${selected.length}）',
          icon: const Icon(Icons.delete_outline, size: 18),
          onPressed: busy || selected.isEmpty ? null : () => run(bulk),
        ),
        if (selected.isNotEmpty) Text('已选 ${selected.length} 项'),
      ],
    );
    final stamp = updated
        ?.toLocal()
        .toString()
        .split(' ')
        .last
        .split('.')
        .first;
    Widget line({
      required Widget checkbox,
      required List<Widget> values,
      required Widget buttons,
      bool header = false,
    }) => Container(
      height: header ? 42 : 48,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: header
            ? Theme.of(context).colorScheme.surfaceContainerHighest
            : Theme.of(context).colorScheme.surface,
        border: const Border(bottom: BorderSide(color: Color(0xffe2e9f4))),
      ),
      child: Row(
        children: [
          SizedBox(width: 32, child: checkbox),
          const SizedBox(width: 8),
          for (var i = 0; i < values.length; i++)
            Expanded(
              flex: const [28, 26, 20, 16][i],
              child: Padding(
                padding: const EdgeInsets.only(right: 10),
                child: values[i],
              ),
            ),
          SizedBox(
            width: 96,
            child: Align(alignment: Alignment.centerRight, child: buttons),
          ),
        ],
      ),
    );
    Widget cell(dynamic value, {bool header = false}) {
      final text = value == null || value.toString().isEmpty
          ? '—'
          : header
          ? _ui(context, value.toString())
          : value.toString();
      return Tooltip(
        message: text,
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: header
                ? Theme.of(context).colorScheme.onSurfaceVariant
                : Theme.of(context).colorScheme.onSurface,
            fontSize: 13,
            fontWeight: header ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      );
    }

    final header = line(
      header: true,
      checkbox: Checkbox(
        value: ids.isNotEmpty && ids.every(selected.contains),
        onChanged: busy || ids.isEmpty
            ? null
            : (v) => setState(() {
                if (v == true) {
                  selected.addAll(ids);
                } else {
                  selected.removeAll(ids);
                }
              }),
      ),
      values: [
        cell(images ? '仓库' : '名称', header: true),
        cell(images ? '标签' : '镜像名称', header: true),
        if (images)
          cell('镜像 ID', header: true)
        else
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 30),
              ),
              onPressed: () => setState(() {
                sort = sort == 1 ? -1 : 1;
                page = 0;
              }),
              child: Text(
                '状态 ${sort == 1
                    ? '↑'
                    : sort == -1
                    ? '↓'
                    : '↕'}',
              ),
            ),
          ),
        cell(images ? '大小' : '端口', header: true),
      ],
      buttons: cell('操作', header: true),
    );
    Widget item(_Json row) {
      final commands = images
          ? ['save', 'remove_image']
          : row['State'] == 'running'
          ? ['stop', 'restart']
          : ['start', if (removable(row)) 'remove'];
      const icons = {
        'save': Icons.file_download_outlined,
        'remove_image': Icons.delete_outline,
        'start': Icons.play_arrow_outlined,
        'stop': Icons.stop_outlined,
        'restart': Icons.refresh,
        'remove': Icons.delete_outline,
      };
      final status = '${row['Status'] ?? ''}';
      return line(
        checkbox: Checkbox(
          value: selected.contains(row['ID']),
          onChanged: busy || !removable(row)
              ? null
              : (v) => setState(() {
                  if (v == true) {
                    selected.add(row['ID']);
                  } else {
                    selected.remove(row['ID']);
                  }
                }),
        ),
        values: [
          cell(images ? imageField(row['Repository'], '未命名镜像') : name(row)),
          cell(images ? imageField(row['Tag'], '无标签') : row['Image']),
          if (images)
            cell(row['ID'])
          else
            Row(
              children: [
                Icon(
                  Icons.circle,
                  size: 7,
                  color: status.contains('(unhealthy)')
                      ? const Color(0xffc24841)
                      : row['State'] == 'running'
                      ? const Color(0xff25845e)
                      : muted,
                ),
                const SizedBox(width: 6),
                Expanded(child: cell(status)),
              ],
            ),
          cell(row[images ? 'Size' : 'Ports']),
        ],
        buttons: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final command in commands)
              IconButton(
                tooltip: actions[command],
                icon: Icon(icons[command], size: 17),
                constraints: const BoxConstraints.tightFor(
                  width: 34,
                  height: 34,
                ),
                padding: EdgeInsets.zero,
                onPressed: busy ? null : () => run(() => act(command, row)),
              ),
          ],
        ),
      );
    }

    final table = Column(
      children: [
        header,
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    busy
                        ? '正在读取…'
                        : query.isNotEmpty
                        ? '没有匹配项'
                        : '暂无资源',
                  ),
                )
              : ListView.builder(
                  itemCount: visible.length,
                  itemBuilder: (_, i) => item(visible[i]),
                ),
        ),
      ],
    );
    final panel = Card(
      clipBehavior: Clip.antiAlias,
      color: Theme.of(context).colorScheme.surface,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 12, 8),
            child: Row(
              children: [
                const Expanded(
                  child: _UiLabel(
                    '容器与镜像',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: ink,
                    ),
                  ),
                ),
                if (stamp != null)
                  Text(
                    '更新于 $stamp',
                    style: const TextStyle(fontSize: 12, color: muted),
                  ),
                IconButton(
                  tooltip: _ui(context, '刷新'),
                  onPressed: busy ? null : () => run(refresh),
                  icon: const Icon(Icons.refresh, size: 17),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: LayoutBuilder(
              builder: (_, c) => c.maxWidth >= 690
                  ? Row(
                      children: [
                        controls,
                        const Spacer(),
                        SizedBox(
                          width: min(320, c.maxWidth * .36),
                          child: filter,
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [controls, const SizedBox(height: 6), filter],
                    ),
            ),
          ),
          if (images)
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: dragOver ? paleBlue : const Color(0xfff6f8ff),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: dragOver ? brandBlue : const Color(0xffb9c9f0),
                ),
              ),
              child: Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Icon(
                    Icons.drive_folder_upload_outlined,
                    size: 20,
                    color: brandBlue,
                  ),
                  Text(
                    dragOver ? '松开以导入镜像' : '拖入镜像归档文件',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const _UiLabel(
                    '上传后自动导入 Docker，单文件上限 10 GiB',
                    style: TextStyle(color: muted, fontSize: 12),
                  ),
                  FilledButton(
                    onPressed: busy ? null : () => run(chooseArchives),
                    child: const _UiLabel('选择文件'),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => run(() => act('load')),
                    child: const _UiLabel('从服务器路径导入'),
                  ),
                ],
              ),
            ),
          if (busy) const LinearProgressIndicator(minHeight: 2),
          if (note.isNotEmpty) _CopyableText(note, maxHeight: 90),
          Expanded(
            child: LayoutBuilder(
              builder: (_, c) => c.maxWidth >= 720
                  ? table
                  : SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: 720,
                        height: c.maxHeight,
                        child: table,
                      ),
                    ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Text('${filtered.length} 条 · 第 ${current + 1}/$pages 页'),
                IconButton(
                  onPressed: current == 0
                      ? null
                      : () => setState(() => page = current - 1),
                  icon: const Icon(Icons.chevron_left),
                ),
                IconButton(
                  onPressed: current + 1 >= pages
                      ? null
                      : () => setState(() => page = current + 1),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return DropTarget(
      enable: images && !busy,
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
        child: panel,
      ),
    );
  }
}
