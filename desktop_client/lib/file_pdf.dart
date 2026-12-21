part of 'main.dart';

void openPdfFileWindow(
  BuildContext context, {
  required String name,
  required String path,
  required Uint8List bytes,
}) {
  _openFloatingEditor(
    context,
    (_, close) =>
        _PdfWindow(name: name, path: path, bytes: bytes, close: close),
    title: name,
    iconAsset: 'assets/macos-icons/pdf.png',
  );
}

class _PdfWindow extends StatefulWidget {
  const _PdfWindow({
    required this.name,
    required this.path,
    required this.bytes,
    required this.close,
  });
  final String name, path;
  final Uint8List bytes;
  final VoidCallback close;
  @override
  State<_PdfWindow> createState() => _PdfWindowState();
}

class _PdfWindowState extends State<_PdfWindow> {
  bool large = false;
  bool? night;
  MethodChannel? channel;

  @override
  Widget build(BuildContext context) {
    final dark = night ?? Theme.of(context).brightness == Brightness.dark;
    final en = _english(context);
    Widget action(String method, IconData icon, String label) => IconButton(
      tooltip: label,
      iconSize: 18,
      icon: Icon(icon),
      onPressed: channel == null
          ? null
          : () => channel!.invokeMethod<void>(method),
    );
    return MacFileWindow(
      title: widget.name,
      path: widget.path,
      large: large,
      dark: dark,
      status: 'PDF',
      statusColor: dark ? Colors.white70 : muted,
      borderOnForeground: false,
      onToggleLarge: () => setState(() => large = !large),
      onToggleDark: () => setState(() => night = !dark),
      onClose: widget.close,
      actions: [
        action('zoomOut', Icons.zoom_out, en ? 'Zoom out' : '缩小页面'),
        action('fit', Icons.fit_screen_outlined, en ? 'Fit page' : '适合窗口'),
        action('zoomIn', Icons.zoom_in, en ? 'Zoom in' : '放大页面'),
      ],
      child: AppKitView(
        viewType: 'xingxun/pdf',
        creationParams: widget.bytes,
        creationParamsCodec: const StandardMessageCodec(),
        gestureRecognizers: {
          Factory<EagerGestureRecognizer>(() => EagerGestureRecognizer()),
        },
        onPlatformViewCreated: (id) {
          if (mounted) {
            setState(() => channel = MethodChannel('xingxun/pdf/$id'));
          }
        },
      ),
    );
  }
}
