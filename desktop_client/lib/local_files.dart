part of 'main.dart';

/// 本地文件浏览面板：把本机目录映射到文件管理里，和远程目录互相拷贝。
///
/// 沙盒应用只能访问「用户选择过的目录」和「下载目录」，所以这里默认打开
/// 下载目录，其它位置用「选择目录…」授权后即可浏览。
class LocalBrowserPanel extends StatefulWidget {
  const LocalBrowserPanel({
    super.key,
    required this.initialDirectory,
    required this.remoteCount,
    required this.onDirectoryChanged,
    required this.onUpload,
    required this.onDownloadHere,
  });

  /// 打开时的本地目录。
  final String initialDirectory;

  /// 远程当前选中的条目数，用来决定「粘贴远程文件」是否可用。
  final int remoteCount;

  /// 目录变化时回传给文件面板，下次打开直接停在这里。
  final ValueChanged<String> onDirectoryChanged;

  /// 把本地选中的条目上传到远程当前目录。
  final Future<void> Function(List<String> paths) onUpload;

  /// 把远程选中的条目下载到这个本地目录。
  final Future<void> Function(String directory) onDownloadHere;

  @override
  State<LocalBrowserPanel> createState() => _LocalBrowserPanelState();
}

class _LocalEntry {
  _LocalEntry(
    this.name,
    this.path, {
    required this.isDirectory,
    required this.isFile,
    this.size = 0,
    this.modified,
  });

  final String name;
  final String path;
  final bool isDirectory, isFile;
  final int size;
  final DateTime? modified;
}

class _LocalBrowserPanelState extends State<LocalBrowserPanel> {
  late String path = widget.initialDirectory;
  final thumbnails = _FileThumbnails();
  List<_LocalEntry> entries = [];
  final selected = <String>{};
  String? error;
  bool loading = false;
  bool uploading = false;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final dir = Directory(path);
      final rows = <_LocalEntry>[];
      await for (final item in dir.list(followLinks: false)) {
        final name = item.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        final stat = await item.stat();
        rows.add(
          _LocalEntry(
            name,
            item.path,
            isDirectory: stat.type == FileSystemEntityType.directory,
            isFile: item is File && stat.type == FileSystemEntityType.file,
            size: stat.size,
            modified: stat.modified,
          ),
        );
      }
      rows.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      if (!mounted) return;
      setState(() {
        entries = rows;
        loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        loading = false;
        error = '无法读取 $path：${_friendlyFsError(e)}';
        entries = [];
      });
    }
  }

  String _friendlyFsError(Object error) {
    if (error is FileSystemException) {
      return error.osError?.message ?? error.message;
    }
    return error.toString();
  }

  Future<void> enter(String target) async {
    path = target;
    selected.clear();
    widget.onDirectoryChanged(target);
    await load();
  }

  Future<void> goUp() async {
    final parent = Directory(path).parent;
    if (parent.path == path) return;
    await enter(parent.path);
  }

  Future<void> chooseDirectory() async {
    final picked = await FilePicker.pickDirectory(dialogTitle: '选择本地目录');
    if (picked == null) return;
    await enter(localPathFrom(picked));
  }

  Future<void> upload() async {
    if (selected.isEmpty || uploading) return;
    setState(() => uploading = true);
    try {
      await widget.onUpload(selected.toList());
      if (!mounted) return;
      setState(() => uploading = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('已上传 ${selected.length} 项到远程当前目录')),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        uploading = false;
        this.error = '$error';
      });
    }
  }

  Future<void> downloadHere() async {
    await widget.onDownloadHere(path);
    if (!mounted) return;
    await load();
  }

  Future<void> copyToClipboard() async {
    final files = selected.toList();
    if (files.isEmpty) return;
    try {
      await Pasteboard.writeFiles(files);
      if (mounted) {
        ScaffoldMessenger.maybeOf(
          context,
        )?.showSnackBar(SnackBar(content: Text('已复制 ${files.length} 项到剪贴板')));
      }
    } catch (error) {
      if (mounted) setState(() => this.error = '写入剪贴板失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return MacDialog(
      title: Row(
        children: [
          const Icon(Icons.folder_open_outlined, size: 17),
          const SizedBox(width: 8),
          const Expanded(child: _UiLabel('本地文件')),
          Text(
            '远程选中 ${widget.remoteCount} 项',
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: muted,
            ),
          ),
        ],
      ),
      width: 760,
      content: SizedBox(
        // 窗口小的时候收缩，别把底部按钮挤出可视区。
        height: min(460, max(220, MediaQuery.sizeOf(context).height - 240)),
        width: 700,
        child: Column(
          children: [
            _pathBar(dark),
            if (error != null)
              Container(
                width: double.infinity,
                color: const Color(0xFFFDECEC),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Text(
                  error!,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFFB3261E),
                  ),
                ),
              ),
            Expanded(child: _localQuickLook(_list(dark))),
            _actions(dark),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const _UiLabel('关闭'),
        ),
      ],
    );
  }

  Widget _pathBar(bool dark) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Row(
      children: [
        IconButton(
          tooltip: _ui(context, '上一级'),
          onPressed: path == Directory(path).parent.path ? null : goUp,
          icon: const Icon(Icons.arrow_upward, size: 16),
          visualDensity: VisualDensity.compact,
        ),
        IconButton(
          tooltip: _ui(context, '刷新'),
          onPressed: load,
          icon: const Icon(Icons.refresh, size: 16),
          visualDensity: VisualDensity.compact,
        ),
        const SizedBox(width: 4),
        Expanded(
          child: Container(
            height: 30,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: dark ? const Color(0xFF1B1D21) : const Color(0xFFF3F6FC),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Text(
              path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ),
        const SizedBox(width: 8),
        TextButton.icon(
          onPressed: chooseDirectory,
          icon: const Icon(Icons.folder_open, size: 15),
          label: const _UiLabel('选择目录…'),
        ),
      ],
    ),
  );

  Widget _localIcon(_LocalEntry entry) {
    final fallback = Icon(
      entry.isDirectory
          ? Icons.folder_outlined
          : Icons.insert_drive_file_outlined,
      size: 17,
      color: entry.isDirectory ? const Color(0xFF4B93F0) : muted,
    );
    if (!entry.isFile || !_canPreviewImage(entry.name, entry.size)) {
      return fallback;
    }
    return thumbnails.icon(
      entry: entry,
      identity: entry,
      name: entry.name,
      read: (_) => _readLocalThumbnail(entry),
      size: 34,
      fallback: fallback,
    );
  }

  Widget _list(bool dark) => Container(
    decoration: BoxDecoration(
      border: Border.all(
        color: dark ? const Color(0xFF2F333A) : const Color(0xFFE3E9F2),
      ),
      borderRadius: BorderRadius.circular(8),
    ),
    child: loading
        ? const Center(
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        : entries.isEmpty
        ? Center(
            child: Text(
              _ui(context, '这个目录是空的'),
              style: const TextStyle(fontSize: 12, color: muted),
            ),
          )
        : ListView.builder(
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              final picked = selected.contains(entry.path);
              return ListTile(
                dense: true,
                selected: picked,
                selectedTileColor: paleBlue,
                leading: _localIcon(entry),
                title: Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
                subtitle: Text(
                  entry.isDirectory ? '目录' : _formatSize(entry.size),
                  style: const TextStyle(fontSize: 11, color: muted),
                ),
                trailing: entry.modified == null
                    ? null
                    : Text(
                        entry.modified!.toLocal().toString().split('.').first,
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                // 目录：单击进入（和文件管理的远程列表一致）；文件：单击选中。
                onTap: entry.isDirectory
                    ? () => enter(entry.path)
                    : () => setState(() {
                        if (!selected.remove(entry.path)) {
                          selected.add(entry.path);
                        }
                      }),
              );
            },
          ),
  );

  Widget _actions(bool dark) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Row(
      children: [
        Text(
          selected.isEmpty
              ? _ui(context, '未选择本地文件')
              : '已选 ${selected.length} 项',
          style: const TextStyle(fontSize: 12, color: muted),
        ),
        if (selected.length == 1 && isGalleryImage(selected.single))
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                _english(context) ? 'Space to preview' : '空格键快速预览',
                style: const TextStyle(fontSize: 11, color: muted),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          )
        else
          const Spacer(),
        TextButton.icon(
          onPressed: selected.isEmpty ? null : copyToClipboard,
          icon: const Icon(Icons.copy_all_outlined, size: 15),
          label: const _UiLabel('复制'),
        ),
        const SizedBox(width: 6),
        FilledButton.icon(
          onPressed: selected.isEmpty || uploading ? null : upload,
          icon: uploading
              ? const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.upload_outlined, size: 15),
          label: const _UiLabel('上传到远程'),
        ),
        const SizedBox(width: 8),
        OutlinedButton.icon(
          onPressed: widget.remoteCount == 0 ? null : downloadHere,
          icon: const Icon(Icons.download_outlined, size: 15),
          label: const _UiLabel('远程文件下载到此'),
        ),
      ],
    ),
  );
}
