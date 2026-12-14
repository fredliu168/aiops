part of 'main.dart';

const videoFileExtensions = {
  'mp4',
  'mkv',
  'mov',
  'avi',
  'webm',
  'm4v',
  'wmv',
  'flv',
  'mpeg',
  'mpg',
  'ts',
};

class VideoReaderWindow extends StatefulWidget {
  const VideoReaderWindow({
    super.key,
    required this.name,
    required this.path,
    required this.api,
    required this.target,
    required this.onClose,
  });
  final String name, path, target;
  final ServerApi api;
  final VoidCallback onClose;
  @override
  State<VideoReaderWindow> createState() => _VideoReaderWindowState();
}

class _VideoReaderWindowState extends State<VideoReaderWindow> {
  media.Player? player;
  media_video.VideoController? controller;
  VideoStreamSource? source;
  StreamSubscription<String>? errors;
  String? error;
  bool large = false;

  @override
  void initState() {
    super.initState();
    unawaited(open());
  }

  Future<void> open() async {
    try {
      final transfer = _FileTransfer(widget.api, {
        'direction': 'download',
        'path': widget.target,
      });
      final metadata = await transfer.download(0, probe: true);
      if (!mounted) return;
      final stream = VideoStreamSource(metadata.total, (offset) async {
        final reply = await transfer.download(offset);
        if (reply.version != metadata.version ||
            reply.total != metadata.total) {
          throw StateError('视频文件已更改，请重新打开');
        }
        return reply.bytes;
      });
      source = stream;
      final uri = await stream.start();
      if (!mounted) {
        await stream.close();
        return;
      }
      media.MediaKit.ensureInitialized();
      final value = media.Player();
      player = value;
      controller = media_video.VideoController(value);
      errors = value.stream.error.listen((message) {
        if (mounted) setState(() => error = '视频播放失败：$message');
      });
      setState(() {});
      await value.open(media.Media(uri.toString()));
    } catch (failure) {
      if (mounted) setState(() => error = '无法播放视频：$failure');
    }
  }

  @override
  void dispose() {
    unawaited(errors?.cancel());
    unawaited(player?.dispose());
    unawaited(source?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MacFileWindow(
    title: widget.name,
    path: widget.path,
    large: large,
    dark: true,
    onToggleLarge: () => setState(() => large = !large),
    onToggleDark: () {},
    onClose: widget.onClose,
    status: '视频播放',
    hint: '播放 / 暂停 · 拖动进度条定位 · 音量调节',
    child: ColoredBox(
      color: Colors.black,
      child: error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  error!,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            )
          : controller == null
          ? const Center(child: CircularProgressIndicator())
          : media_video.Video(controller: controller!),
    ),
  );
}
