part of 'main.dart';

/// Both the file manager and the picker use paths relative to FILE_ROOT.
List<MusicTrack> _serverSongs(
  String directory,
  Iterable<Map<String, dynamic>> entries, {
  bool showHidden = false,
}) {
  final songs = <MusicTrack>[];
  for (final row in entries) {
    final name = row['name'];
    if (row['kind'] != 'file' ||
        row['bytes'] == 0 ||
        name is! String ||
        !_validFileName(name) ||
        (!showHidden && name.startsWith('.'))) {
      continue;
    }
    final track = MusicTrack(
      path: directory.isEmpty ? name : '$directory/$name',
      source: MusicSource.remote,
    );
    if (audioExtensions.contains(track.extension)) songs.add(track);
  }
  return songs;
}

typedef _MusicFolder = ({List<String> folders, List<MusicTrack> songs});

class _MusicFolderDialog extends StatefulWidget {
  const _MusicFolderDialog({required this.api, required this.serverName});

  final ServerApi api;
  final String serverName;

  @override
  State<_MusicFolderDialog> createState() => _MusicFolderDialogState();
}

class _MusicFolderDialogState extends State<_MusicFolderDialog> {
  String path = '';
  _MusicFolder? listing;
  bool recursive = false;
  _ImageRequest? request;
  String? scanning;
  String? error;

  @override
  void initState() {
    super.initState();
    _open('');
  }

  void _cancel() {
    request?.cancel();
    request = null;
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  Future<_MusicFolder> _read(String dir, _ImageRequest task) async {
    final folders = <String>{};
    final songs = <MusicTrack>{};
    await for (final page in _directoryPages(
      widget.api,
      dir,
      hideHidden: true,
      check: () {
        if (task != request) throw StateError('已取消');
      },
    )) {
      for (final row in page.entries) {
        if (row case {'kind': 'dir', 'name': String name}) {
          if (_validFileName(name) && !name.startsWith('.')) folders.add(name);
        }
      }
      songs.addAll(_serverSongs(dir, page.entries));
    }
    int compare(String a, String b) {
      final order = a.toLowerCase().compareTo(b.toLowerCase());
      return order == 0 ? a.compareTo(b) : order;
    }

    return (
      folders: folders.toList()..sort(compare),
      songs: songs.toList()..sort((a, b) => compare(a.path, b.path)),
    );
  }

  Future<void> _open(String dir, {bool scan = false}) async {
    _cancel();
    final task = _ImageRequest(timeoutMessage: '目录读取超时');
    setState(() {
      request = task;
      path = dir;
      error = null;
      if (!scan) listing = null;
    });
    try {
      if (!scan) {
        final result = await task.run(() => _read(dir, task));
        if (task == request) listing = result;
        return;
      }

      // Reuse the listing the user saw. Only commit the queue after the
      // complete traversal, so cancelling or retrying cannot add half an album.
      final songs = [...listing!.songs];
      await task.run(() async {
        final pending = <String>[];
        void enqueue(String base, _MusicFolder folder) {
          for (final name in folder.folders.reversed) {
            pending.add(base.isEmpty ? name : '$base/$name');
          }
        }

        enqueue(dir, listing!);
        while (pending.isNotEmpty && task == request) {
          final child = pending.removeLast();
          setState(() => scanning = child);
          final result = await _read(child, task);
          songs.addAll(result.songs);
          enqueue(child, result);
        }
      });
      if (mounted && task == request) Navigator.pop(context, songs);
    } catch (_) {
      if (task == request) error = scanning ?? dir;
    } finally {
      if (mounted && task == request) {
        setState(() {
          request = null;
          scanning = null;
        });
      }
    }
  }

  void _add() {
    if (recursive && listing!.folders.isNotEmpty) {
      _open(path, scan: true);
    } else {
      Navigator.pop(context, listing!.songs);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final folders = listing?.folders ?? const <String>[];
    final songs = listing?.songs ?? const <MusicTrack>[];
    final ready = request == null && error == null;
    final canAdd =
        ready && (songs.isNotEmpty || (recursive && folders.isNotEmpty));
    final location = '${widget.serverName}  /$path';
    return PopScope<List<MusicTrack>>(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _cancel();
      },
      child: MacDialog(
        width: 520,
        title: const _UiLabel('选择服务器目录'),
        content: SizedBox(
          height: (MediaQuery.sizeOf(context).height - 210).clamp(200.0, 340.0),
          child: Column(
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: _ui(context, '上一级'),
                    icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                    onPressed: path.isEmpty || scanning != null
                        ? null
                        : () => _open(
                            path.substring(0, max(0, path.lastIndexOf('/'))),
                          ),
                  ),
                  Expanded(
                    child: Tooltip(
                      message: location,
                      child: Text(
                        location,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: _ui(context, '刷新'),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    onPressed: request == null ? () => _open(path) : null,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Material(
                  color: colors.surface,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(color: colors.outlineVariant),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: _contents(folders, songs, colors),
                ),
              ),
              Row(
                children: [
                  Checkbox(
                    value: recursive,
                    onChanged: ready
                        ? (value) => setState(() => recursive = value!)
                        : null,
                  ),
                  InkWell(
                    onTap: ready
                        ? () => setState(() => recursive = !recursive)
                        : null,
                    child: const _UiLabel('包含子目录'),
                  ),
                  const Spacer(),
                  if (ready && songs.isNotEmpty)
                    Text(
                      _english(context)
                          ? '${songs.length} tracks in this folder'
                          : '当前目录 ${songs.length} 首',
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: canAdd ? _add : null,
            child: const _UiLabel('添加此目录'),
          ),
        ],
      ),
    );
  }

  Widget _contents(
    List<String> folders,
    List<MusicTrack> songs,
    ColorScheme colors,
  ) {
    if (request != null || error != null) {
      final location = scanning ?? error;
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (error == null) ...[
              const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(height: 8),
              _UiLabel(scanning == null ? '读取中…' : '正在扫描子目录…'),
            ] else
              const _UiLabel('无法读取服务器目录'),
            if (location != null)
              Text('/$location', maxLines: 1, overflow: TextOverflow.ellipsis),
            if (error != null)
              TextButton(
                onPressed: () => _open(path, scan: listing != null),
                child: const _UiLabel('重试'),
              ),
          ],
        ),
      );
    }
    if (folders.isEmpty && songs.isEmpty) {
      return const Center(child: _UiLabel('未找到可播放的音频'));
    }
    return ListView.builder(
      key: ValueKey(path),
      padding: const EdgeInsets.all(5),
      itemExtent: 36,
      itemCount: folders.length + songs.length,
      itemBuilder: (context, i) {
        final folder = i < folders.length;
        final name = folder ? folders[i] : songs[i - folders.length].name;
        return InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: folder
              ? () => _open(path.isEmpty ? name : '$path/$name')
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Icon(
                  folder ? Icons.folder_rounded : Icons.music_note_rounded,
                  color: folder
                      ? const Color(0xff46a6ed)
                      : colors.onSurfaceVariant,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (folder)
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: colors.onSurfaceVariant,
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
