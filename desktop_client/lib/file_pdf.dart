part of 'main.dart';

bool _embeddedDocument(String name) => const {
  'pdf',
  'doc',
  'docx',
  'docm',
  'xls',
  'xlsx',
  'xlsm',
}.contains(name.split('.').last.toLowerCase());

void openDocumentFileWindow(
  BuildContext context, {
  required String name,
  required String path,
  required Uint8List bytes,
}) {
  final ext = name.split('.').last.toLowerCase();
  _openFloatingEditor(
    context,
    (_, close) => _DocumentPreviewWindow(
      name: name,
      path: path,
      bytes: bytes,
      close: close,
    ),
    title: name,
    iconAsset: ext == 'pdf'
        ? 'assets/macos-icons/pdf.png'
        : ext.startsWith('xls')
        ? 'assets/macos-icons/excel.png'
        : 'assets/macos-icons/text.png',
  );
}

class _DocumentPreviewWindow extends StatefulWidget {
  const _DocumentPreviewWindow({
    required this.name,
    required this.path,
    required this.bytes,
    required this.close,
  });
  final String name, path;
  final Uint8List bytes;
  final VoidCallback close;
  @override
  State<_DocumentPreviewWindow> createState() => _DocumentPreviewWindowState();
}

class _DocumentPreviewWindowState extends State<_DocumentPreviewWindow> {
  bool large = false;
  bool? night;
  MethodChannel? channel;

  @override
  Widget build(BuildContext context) {
    final ext = widget.name.split('.').last.toLowerCase();
    final pdf = ext == 'pdf';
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
      status: ext.toUpperCase(),
      statusColor: dark ? Colors.white70 : muted,
      borderOnForeground: false,
      onToggleLarge: () => setState(() => large = !large),
      onToggleDark: () => setState(() => night = !dark),
      onClose: widget.close,
      actions: !pdf
          ? const []
          : [
              action('zoomOut', Icons.zoom_out, en ? 'Zoom out' : '缩小页面'),
              action(
                'fit',
                Icons.fit_screen_outlined,
                en ? 'Fit page' : '适合窗口',
              ),
              action('zoomIn', Icons.zoom_in, en ? 'Zoom in' : '放大页面'),
            ],
      child: AppKitView(
        viewType: pdf ? 'xingxun/pdf' : 'xingxun/office',
        creationParams: pdf
            ? widget.bytes
            : {'extension': ext, 'bytes': widget.bytes},
        creationParamsCodec: const StandardMessageCodec(),
        gestureRecognizers: {
          Factory<EagerGestureRecognizer>(() => EagerGestureRecognizer()),
        },
        onPlatformViewCreated: (id) {
          if (pdf && mounted) {
            setState(() => channel = MethodChannel('xingxun/pdf/$id'));
          }
        },
      ),
    );
  }
}
