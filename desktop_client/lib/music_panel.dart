part of 'main.dart';

const _demos = [
  MusicTrack(path: 'music/nightfall.mp3', source: MusicSource.asset),
  MusicTrack(path: 'music/daybreak.mp3', source: MusicSource.asset),
];

extension _DesktopMusic on _DesktopHomeState {
  // One queue per connection, independent of the file window that opened it.
  MusicPlayer get _player {
    final api = _api;
    return _music ??= MusicPlayer(
      openRemote: api == null
          ? null
          : (track) => openRemoteMedia(api, track.path, track.extension),
    )..add(_demos);
  }

  void _closeMusic() {
    _music?.dispose();
    _music = null;
  }

  Widget _musicPanel() =>
      MusicPanel(player: _player, onAddFolder: _addMusicFolder);

  Future<void> _addMusicFolder() async {
    final api = _api;
    final server = _activeServer;
    if (api == null || server == null) {
      _openSection('servers');
      _message(_ui(context, '请先连接服务器再添加目录'));
      return;
    }
    final player = _player;
    final songs = await showMacDialog<List<MusicTrack>>(
      context: context,
      builder: (_) => _MusicFolderDialog(
        api: api,
        serverName: server.name.isEmpty ? server.origin : server.name,
      ),
    );
    if (!mounted || _api != api || _music != player || songs == null) return;
    if (songs.isEmpty) {
      _message(_ui(context, '未找到可播放的音频'));
      return;
    }
    if (_onlyDemos(player)) player.clear();
    final before = player.tracks.length;
    player.add(songs);
    final added = player.tracks.length - before;
    _message(
      added == 0
          ? _ui(context, '歌曲已在播放列表中')
          : _english(context)
          ? 'Added $added ${added == 1 ? 'track' : 'tracks'}'
          : '已添加 $added 首歌曲',
    );
  }

  void _playRemoteMusic(List<MusicTrack> album, int start) {
    final player = _player;
    if (_onlyDemos(player)) player.clear();
    player.add(album);
    unawaited(player.playAt(player.tracks.indexOf(album[start])));
    _openSection('music');
  }
}

bool _onlyDemos(MusicPlayer player) =>
    player.tracks.every((track) => track.source == MusicSource.asset);

String _musicTime(Duration value) {
  String digits(int v) => v.toString().padLeft(2, '0');
  return '${value.inMinutes}:${digits(value.inSeconds % 60)}';
}

typedef _MusicTags = ({String? title, String? artist, Uint8List? cover});

// Local tags are optional. Parse them off the UI isolate, only for the current
// song, and never download a remote track just to get its artwork.
_MusicTags? _readTags(String path) {
  try {
    final data = readMetadata(File(path), getImage: true);
    final cover = data.pictures.firstOrNull?.bytes;
    String? label(String? text) =>
        (text?.trim().isNotEmpty ?? false) ? text!.trim() : null;
    return (
      title: label(data.title),
      artist: label(data.artist),
      cover: cover != null && cover.length <= 8 * 1024 * 1024 ? cover : null,
    );
  } catch (_) {
    return null;
  }
}

extension _MusicLabels on MusicTrack {
  String displayName(BuildContext context) {
    if (source != MusicSource.asset) return title;
    return _ui(context, this == _demos.first ? '夜航' : '晨光');
  }

  String subtitle(BuildContext context) => switch (source) {
    MusicSource.asset => _ui(context, '星巡'),
    MusicSource.local => '${_ui(context, '本地文件')} · ${extension.toUpperCase()}',
    MusicSource.remote =>
      '${path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : _ui(context, '工作目录')} · ${extension.toUpperCase()}',
  };

  Duration get demoDuration => source == MusicSource.asset
      ? Duration(seconds: this == _demos.first ? 50 : 48)
      : Duration.zero;
}

const _musicAccent = Color(0xffde3758);

class MusicPanel extends StatefulWidget {
  const MusicPanel({super.key, required this.player, this.onAddFolder});
  final MusicPlayer player;
  final VoidCallback? onAddFolder;

  @override
  State<MusicPanel> createState() => _MusicPanelState();
}

class _MusicPanelState extends State<MusicPanel> {
  MusicPlayer get player => widget.player;
  final focus = FocusNode(debugLabel: 'music');
  final queue = ScrollController();
  static const rowHeight = 62.0;
  _MusicTags? tags;
  MusicTrack? current;
  double audibleVolume = .8;

  @override
  void initState() {
    super.initState();
    player.addListener(_trackChanged);
    _trackChanged();
  }

  @override
  void didUpdateWidget(MusicPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (player == oldWidget.player) return;
    oldWidget.player.removeListener(_trackChanged);
    player.addListener(_trackChanged);
    _trackChanged();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final window = context
        .dependOnInheritedWidgetOfExactType<_DesktopWindowTitleScope>();
    if (window?.active ?? true) focus.requestFocus();
  }

  @override
  void dispose() {
    player.removeListener(_trackChanged);
    focus.dispose();
    queue.dispose();
    super.dispose();
  }

  void _trackChanged() {
    final track = player.current;
    if (current == track) return;
    current = track;
    tags = null;
    if (track == null) return;
    if (track.source == MusicSource.local) {
      compute(_readTags, track.path).then((value) {
        if (mounted && current == track) setState(() => tags = value);
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealCurrent());
  }

  void _revealCurrent() {
    if (!mounted || !queue.hasClients || player.index < 0) return;
    final view = queue.position;
    final top = player.index * rowHeight;
    if (top < view.pixels ||
        top + rowHeight > view.pixels + view.viewportDimension) {
      queue.jumpTo(top.clamp(0, view.maxScrollExtent));
    }
  }

  Future<void> _openLocal() async {
    try {
      final selection = await FilePicker.pickFiles(
        dialogTitle: _ui(context, '打开本地音乐'),
        type: FileType.custom,
        allowedExtensions: audioExtensions.toList(),
      );
      if (!mounted || selection.isEmpty) return;
      final tracks = selection
          .map(
            (file) => MusicTrack(
              path: file.path ?? localPathFrom(file.uri),
              source: MusicSource.local,
            ),
          )
          .where((track) => audioExtensions.contains(track.extension))
          .toList();
      if (tracks.isEmpty) throw const FormatException();
      if (_onlyDemos(player)) player.clear();
      player.add(tracks, play: player.tracks.isEmpty);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: _UiLabel('无法添加音乐，请检查文件格式和读取权限')));
    }
  }

  Future<void> _clear() async {
    final confirmed = await showMacDialog<bool>(
      context: context,
      builder: (context) => MacDialog(
        title: const _UiLabel('清空列表'),
        content: const _UiLabel('停止播放并移除所有歌曲？原文件会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const _UiLabel('清空'),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) player.clear();
  }

  @override
  Widget build(BuildContext context) {
    final theme = _macPanelTheme(Theme.of(context));
    final framed =
        context.getInheritedWidgetOfExactType<_DesktopWindowTitleScope>() !=
        null;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.space): player.toggle,
        const SingleActivator(LogicalKeyboardKey.arrowLeft): player.previous,
        const SingleActivator(LogicalKeyboardKey.arrowRight): player.next,
      },
      child: Focus(
        focusNode: focus,
        child: Theme(
          data: theme,
          child: Material(
            clipBehavior: Clip.antiAlias,
            color: theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(framed ? 0 : 12),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide =
                    constraints.maxWidth >= 670 && constraints.maxHeight >= 388;
                return ListenableBuilder(
                  listenable: player,
                  builder: (context, _) {
                    final controls = _controls(
                      context,
                      compactWidth: wide ? null : constraints.maxWidth,
                    );
                    final list = Expanded(
                      child: _playlist(context, wide: wide),
                    );
                    if (wide) {
                      return Row(
                        children: [
                          Expanded(child: controls),
                          list,
                        ],
                      );
                    }
                    return Column(
                      children: [
                        SizedBox(
                          height: min(132, constraints.maxHeight * .56),
                          child: controls,
                        ),
                        list,
                      ],
                    );
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _controls(BuildContext context, {double? compactWidth}) {
    final compact = compactWidth != null;
    final track = player.current;
    final dawn = track == _demos.last;
    final title =
        tags?.title ?? track?.displayName(context) ?? _ui(context, '暂无歌曲');
    final subtitle = player.failed
        ? _ui(context, '播放失败，点击重试或切换歌曲')
        : tags?.artist ?? track?.subtitle(context) ?? _ui(context, '添加服务器目录');
    final caption = Column(
      crossAxisAlignment: compact
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: Colors.white,
            fontSize: compact ? 15 : 22,
            height: 1.25,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Tooltip(
          message: subtitle,
          child: Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: player.failed ? const Color(0xffffb6ae) : Colors.white70,
              fontSize: compact ? 11 : 13,
              height: 1.25,
            ),
          ),
        ),
      ],
    );
    final cover = _MusicCover(track: track, image: tags?.cover, large: true);
    final timeline = _MusicTimeline(key: ValueKey(track), player: player);
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: dawn
              ? const [Color(0xffa47456), Color(0xff3d5554), Color(0xff182e35)]
              : const [Color(0xff39568e), Color(0xff293654), Color(0xff141e36)],
        ),
      ),
      child: Center(
        child: compact
            ? FittedBox(
                fit: BoxFit.scaleDown,
                child: SizedBox(
                  width: (compactWidth - 32).clamp(340.0, 640.0),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          SizedBox.square(dimension: 44, child: cover),
                          const SizedBox(width: 12),
                          Expanded(child: caption),
                          SizedBox(width: 116, child: _volume(context)),
                        ],
                      ),
                      timeline,
                      _transport(context, compact: true),
                    ],
                  ),
                ),
              )
            : Padding(
                padding: const EdgeInsets.fromLTRB(32, 28, 32, 18),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 380),
                  child: Column(
                    children: [
                      Expanded(
                        child: Center(
                          child: AspectRatio(aspectRatio: 1, child: cover),
                        ),
                      ),
                      const SizedBox(height: 22),
                      caption,
                      const SizedBox(height: 12),
                      timeline,
                      const SizedBox(height: 10),
                      _transport(context, compact: false),
                      const SizedBox(height: 14),
                      SizedBox(width: 208, child: _volume(context)),
                    ],
                  ),
                ),
              ),
      ),
    );
  }

  Widget _transport(BuildContext context, {required bool compact}) {
    Widget button(
      String label,
      IconData icon,
      VoidCallback action, {
      double size = 20,
      bool active = false,
    }) => IconButton(
      tooltip: _ui(context, label),
      onPressed: player.current == null ? null : action,
      style: IconButton.styleFrom(
        foregroundColor: active ? const Color(0xffffb3bf) : Colors.white,
        backgroundColor: active ? Colors.white12 : null,
        disabledForegroundColor: Colors.white38,
        fixedSize: Size.square(compact ? 34 : 42),
        shape: const CircleBorder(),
      ),
      icon: Icon(icon, size: size),
    );
    final repeat = player.repeat;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        button(
          '随机播放',
          Icons.shuffle_rounded,
          player.toggleShuffle,
          active: player.shuffle,
        ),
        button('上一首', Icons.skip_previous_rounded, player.previous, size: 29),
        IconButton(
          tooltip: _ui(
            context,
            player.loading
                ? '取消加载'
                : player.failed
                ? '重试'
                : player.playing
                ? '暂停播放'
                : '播放',
          ),
          onPressed: player.current == null ? null : player.toggle,
          style: IconButton.styleFrom(
            shape: const CircleBorder(),
            fixedSize: Size.square(compact ? 38 : 56),
            backgroundColor: Colors.white,
            disabledBackgroundColor: Colors.white24,
            foregroundColor: const Color(0xff1e2a45),
          ),
          icon: Icon(
            player.loading
                ? Icons.stop_rounded
                : player.failed
                ? Icons.refresh_rounded
                : player.playing
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded,
            size: compact ? 25 : 36,
          ),
        ),
        button('下一首', Icons.skip_next_rounded, player.next, size: 29),
        button(
          switch (repeat) {
            MusicRepeat.off => '关闭循环',
            MusicRepeat.all => '列表循环',
            MusicRepeat.one => '单曲循环',
          },
          repeat == MusicRepeat.one
              ? Icons.repeat_one_rounded
              : Icons.repeat_rounded,
          player.cycleRepeat,
          active: repeat != MusicRepeat.off,
        ),
      ],
    );
  }

  Widget _volume(BuildContext context) {
    final silent = player.volume == 0;
    return Row(
      children: [
        IconButton(
          tooltip: _ui(context, silent ? '取消静音' : '静音'),
          onPressed: () {
            if (!silent) audibleVolume = player.volume;
            player.setVolume(silent ? audibleVolume : 0);
          },
          icon: Icon(
            silent ? Icons.volume_off_rounded : Icons.volume_down_rounded,
            color: Colors.white70,
            size: 19,
          ),
        ),
        Expanded(
          child: _musicSlider(
            context,
            player.volume,
            player.setVolume,
            label: '音量',
          ),
        ),
        const Icon(Icons.volume_up_rounded, color: Colors.white70, size: 18),
      ],
    );
  }

  Widget _playlist(BuildContext context, {required bool wide}) {
    final colors = Theme.of(context).colorScheme;
    final tracks = player.tracks;
    final count = tracks.length;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 10, 10, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${_ui(context, '播放列表')}  $count',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: _ui(context, '打开本地音乐'),
                icon: const Icon(Icons.computer_rounded, size: 18),
                onPressed: _openLocal,
              ),
              if (!_demos.every(tracks.contains))
                IconButton(
                  tooltip: _ui(context, '添加试听曲'),
                  icon: const Icon(Icons.library_music_outlined, size: 18),
                  onPressed: () => player.add(_demos),
                ),
              IconButton(
                tooltip: _ui(context, '清空列表'),
                icon: const Icon(Icons.delete_outline_rounded, size: 19),
                onPressed: tracks.isEmpty ? null : _clear,
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: _ui(context, '添加服务器目录'),
                child: FilledButton.icon(
                  onPressed: widget.onAddFolder,
                  style: FilledButton.styleFrom(
                    backgroundColor: _musicAccent,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 11),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                    textStyle: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  icon: const Icon(Icons.create_new_folder_outlined, size: 17),
                  label: const _UiLabel('添加目录'),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: tracks.isEmpty
              ? Center(
                  child: TextButton(
                    onPressed: () => player.add(_demos),
                    child: const _UiLabel('添加试听曲'),
                  ),
                )
              : NotificationListener<ScrollMetricsNotification>(
                  onNotification: (_) {
                    _revealCurrent();
                    return false;
                  },
                  child: ListView.builder(
                    controller: queue,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    itemExtent: rowHeight,
                    itemCount: count,
                    itemBuilder: (context, i) =>
                        _row(context, tracks[i], i, colors),
                  ),
                ),
        ),
        if (wide && tracks.isNotEmpty) ...[
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 13),
            child: Text(
              _ui(context, '空格 播放或暂停      ← → 切歌'),
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ),
        ],
      ],
    );
  }

  Widget _row(
    BuildContext context,
    MusicTrack track,
    int i,
    ColorScheme colors,
  ) {
    final selected = i == player.index;
    final name = (selected ? tags?.title : null) ?? track.displayName(context);
    final detail = (selected ? tags?.artist : null) ?? track.subtitle(context);
    final duration = selected && player.duration > Duration.zero
        ? player.duration
        : track.demoDuration;
    final accent = colors.brightness == Brightness.dark
        ? const Color(0xffff8196)
        : const Color(0xffca2649);
    return Semantics(
      selected: selected,
      child: Material(
        color: selected ? accent.withValues(alpha: .095) : Colors.transparent,
        borderRadius: BorderRadius.circular(9),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => selected ? player.toggle() : player.playAt(i),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: 42,
                  child: _MusicCover(
                    track: track,
                    image: selected ? tags?.cover : null,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Tooltip(
                    message: track.source == MusicSource.asset
                        ? name
                        : track.path,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: selected ? accent : colors.onSurface,
                          ),
                        ),
                        Text(
                          detail,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (selected && player.loading)
                  const SizedBox.square(
                    dimension: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if (selected && (player.playing || player.failed))
                  Icon(
                    player.failed
                        ? Icons.error_outline_rounded
                        : Icons.equalizer_rounded,
                    size: 18,
                    color: accent,
                  ),
                const SizedBox(width: 8),
                if (duration > Duration.zero)
                  Text(
                    _musicTime(duration),
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                const SizedBox(width: 6),
                IconButton(
                  tooltip: _ui(context, '从列表移除'),
                  onPressed: () => player.remove(i),
                  icon: const Icon(Icons.close_rounded, size: 15),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MusicCover extends StatelessWidget {
  const _MusicCover({
    required this.track,
    required this.image,
    this.large = false,
  });
  final MusicTrack? track;
  final Uint8List? image;
  final bool large;

  @override
  Widget build(BuildContext context) {
    final song = track;
    final radius = BorderRadius.circular(large ? 12 : 6);
    final fallback = CustomPaint(
      painter: _RecordCover(song?.name.hashCode ?? 0),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: large
            ? const [
                BoxShadow(
                  color: Colors.black26,
                  offset: Offset(0, 10),
                  blurRadius: 22,
                ),
              ]
            : null,
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: song?.source == MusicSource.asset
            ? Image.asset('assets/music/${song!.title}.jpg', fit: BoxFit.cover)
            : image == null
            ? fallback
            : Image.memory(
                image!,
                fit: BoxFit.cover,
                cacheWidth: 720,
                errorBuilder: (_, _, _) => fallback,
              ),
      ),
    );
  }
}

/// Stable, distinct sleeves for tracks without embedded art.
class _RecordCover extends CustomPainter {
  const _RecordCover(this.seed);
  final int seed;

  @override
  void paint(ui.Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final center = bounds.center;
    final r = size.shortestSide * .415;
    final color = HSLColor.fromAHSL(1, (seed % 360).toDouble(), .53, .62);
    final paint = ui.Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [color.withLightness(.82).toColor(), color.toColor()],
      ).createShader(bounds);
    canvas.drawRect(bounds, paint);
    const black = Color(0xff141521);
    const shine = Color(0xff484b58);
    paint.shader = const SweepGradient(
      colors: [black, shine, black, black, shine, black, black],
    ).createShader(bounds);
    canvas.drawCircle(center, r, paint);
    paint.shader = null;
    if (r > 50) {
      paint
        ..style = ui.PaintingStyle.stroke
        ..color = Colors.white10;
      for (var i = 0; i < 22; i++) {
        canvas.drawCircle(center, r * (.4 + i * .026), paint);
      }
    }
    paint.style = ui.PaintingStyle.fill;
    canvas.drawCircle(center, r * .34, paint..color = color.toColor());
    canvas.drawCircle(center, r * .055, paint..color = black);
  }

  @override
  bool shouldRepaint(_RecordCover oldDelegate) => oldDelegate.seed != seed;
}

Widget _musicSlider(
  BuildContext context,
  double value,
  ValueChanged<double>? change, {
  required String label,
  ValueChanged<double>? end,
}) {
  return SliderTheme(
    data: SliderTheme.of(context).copyWith(
      trackHeight: 4,
      activeTrackColor: Colors.white,
      inactiveTrackColor: Colors.white30,
      disabledActiveTrackColor: Colors.white,
      disabledInactiveTrackColor: Colors.white30,
      thumbColor: Colors.white,
      disabledThumbColor: Colors.white,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 10),
    ),
    child: Semantics(
      label: _ui(context, label),
      child: Slider(
        value: value.clamp(0.0, 1.0),
        onChanged: change,
        onChangeEnd: end,
      ),
    ),
  );
}

class _MusicTimeline extends StatefulWidget {
  const _MusicTimeline({super.key, required this.player});
  final MusicPlayer player;

  @override
  State<_MusicTimeline> createState() => _MusicTimelineState();
}

class _MusicTimelineState extends State<_MusicTimeline> {
  double? drag;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.player.progress,
    builder: (context, _) => _timeline(context),
  );

  Widget _timeline(BuildContext context) {
    final player = widget.player;
    final length = player.duration.inMilliseconds;
    final position =
        drag ?? (length > 0 ? player.position.inMilliseconds / length : 0.0);
    final start = drag == null
        ? player.position
        : Duration(milliseconds: (length * position).round());
    final total = length > 0
        ? player.duration
        : player.current?.demoDuration ?? Duration.zero;
    const style = TextStyle(
      color: Colors.white70,
      fontSize: 11,
      fontFeatures: [ui.FontFeature.tabularFigures()],
    );
    return Row(
      children: [
        Text(_musicTime(start), style: style),
        Expanded(
          child: _musicSlider(
            context,
            position,
            length > 0 && !player.loading
                ? (v) => setState(() => drag = v)
                : null,
            label: '播放进度',
            end: (v) {
              setState(() => drag = null);
              player.seek(Duration(milliseconds: (v * length).round()));
            },
          ),
        ),
        Text(_musicTime(total), style: style),
      ],
    );
  }
}
