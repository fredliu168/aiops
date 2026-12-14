part of 'main.dart';

/// In-memory preview keeps remote documents inside the authenticated transfer.
class PdfReaderWindow extends StatefulWidget {
  const PdfReaderWindow({
    super.key,
    required this.name,
    required this.path,
    required this.bytes,
    required this.onClose,
  });

  final String name, path;
  final Uint8List bytes;
  final VoidCallback onClose;

  @override
  State<PdfReaderWindow> createState() => _PdfReaderWindowState();
}

class _PdfReaderWindowState extends State<PdfReaderWindow> {
  final controller = pdf.PdfViewerController();
  bool large = false, dark = false;
  int page = 1, pages = 0;

  Future<String?> password() async {
    if (!mounted) return null;
    final input = TextEditingController();
    try {
      return await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('PDF 密码'),
          content: TextField(
            controller: input,
            autofocus: true,
            obscureText: true,
            decoration: const InputDecoration(labelText: '请输入文档密码'),
            onSubmitted: (value) => Navigator.pop(context, value),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, input.text),
              child: const Text('打开'),
            ),
          ],
        ),
      );
    } finally {
      // The dialog finishes its closing animation before disposing its input.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      input.dispose();
    }
  }

  @override
  Widget build(BuildContext context) => MacFileWindow(
    title: widget.name,
    path: widget.path,
    large: large,
    dark: dark,
    onToggleLarge: () => setState(() => large = !large),
    onToggleDark: () => setState(() => dark = !dark),
    onClose: widget.onClose,
    status: pages == 0 ? '正在打开 PDF…' : '第 $page / $pages 页',
    hint: '滚动阅读 · 可选择并复制文字',
    actions: [
      IconButton(
        tooltip: '上一页',
        icon: const Icon(Icons.chevron_left),
        onPressed: pages > 0 && page > 1
            ? () => controller.goToPage(pageNumber: page - 1)
            : null,
      ),
      IconButton(
        tooltip: '下一页',
        icon: const Icon(Icons.chevron_right),
        onPressed: pages > 0 && page < pages
            ? () => controller.goToPage(pageNumber: page + 1)
            : null,
      ),
      IconButton(
        tooltip: '缩小',
        icon: const Icon(Icons.zoom_out),
        onPressed: pages > 0 ? () => controller.zoomDown() : null,
      ),
      IconButton(
        tooltip: '放大',
        icon: const Icon(Icons.zoom_in),
        onPressed: pages > 0 ? () => controller.zoomUp() : null,
      ),
    ],
    child: pdf.PdfViewer.data(
      widget.bytes,
      sourceName: widget.path,
      controller: controller,
      passwordProvider: password,
      params: pdf.PdfViewerParams(
        backgroundColor: dark
            ? const Color(0xFF22252B)
            : const Color(0xFFE5E7EB),
        onViewerReady: (document, _) {
          if (mounted) setState(() => pages = document.pages.length);
        },
        onPageChanged: (value) {
          if (mounted && value != null) setState(() => page = value);
        },
        errorBannerBuilder: (context, error, stack, document) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: SelectableText('无法打开 PDF，文件可能损坏或密码不正确。\n$error'),
          ),
        ),
      ),
    ),
  );
}
