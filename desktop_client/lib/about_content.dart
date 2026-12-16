part of 'main.dart';

class _AboutContent extends StatelessWidget {
  const _AboutContent();

  static const _website = 'https://fredliu168.github.io/xingxun/';
  static const _source = 'https://github.com/fredliu168/aiops';
  static const _logo = AssetImage('assets/app_icon.png');

  Future<void> _open(BuildContext context, String url) async {
    try {
      final result = switch (Platform.operatingSystem) {
        'macos' => await Process.run('/usr/bin/open', [url]),
        'windows' => await Process.run('rundll32.exe', [
          'url.dll,FileProtocolHandler',
          url,
        ]),
        'linux' => await Process.run('xdg-open', [url]),
        _ => null,
      };
      if (result?.exitCode == 0) return;
    } on ProcessException {
      // Offer the URL even when the default browser is unavailable.
    }
    if (!context.mounted) return;
    final en = _english(context);
    await showMacDialog<void>(
      context: context,
      builder: (dialog) => MacDialog(
        title: Text(en ? 'Could not open browser' : '无法打开浏览器'),
        content: Text(url),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(en ? 'Cancel' : '取消'),
          ),
          FilledButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: url));
              if (dialog.mounted) Navigator.pop(dialog);
            },
            child: Text(en ? 'Copy link' : '复制链接'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final name = en ? 'Xingxun' : '星巡';
    final label = Theme.of(context).textTheme.labelLarge!;
    final platform = switch (Platform.operatingSystem) {
      'macos' => 'macOS',
      'windows' => 'Windows',
      'linux' => 'Linux',
      _ => Platform.operatingSystem,
    };
    final title = dark ? const Color(0xfff5f5f7) : const Color(0xff242428);
    final secondary = dark ? const Color(0xffc4c4cb) : const Color(0xff68686f);

    Widget link(String caption, String url, {bool primary = false}) =>
        FilledButton(
          onPressed: () => _open(context, url),
          style: FilledButton.styleFrom(
            backgroundColor: primary
                ? const Color(0xff397cd2)
                : dark
                ? const Color(0xff39393d)
                : const Color(0xfff5f5f7),
            foregroundColor: primary ? Colors.white : title,
            minimumSize: const Size(0, 38),
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
            visualDensity: VisualDensity.standard,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            textStyle: label.copyWith(
              fontSize: 11,
              fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
              letterSpacing: 0,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: Text(caption, textAlign: TextAlign.center)),
              const SizedBox(width: 19),
              const Icon(Icons.north_east_rounded, size: 12),
            ],
          ),
        );

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(24, 27, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 90,
              height: 90,
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: const Color(0xfff3f7f8),
                borderRadius: BorderRadius.circular(22),
              ),
              child: const Image(
                image: _logo,
                filterQuality: FilterQuality.high,
                excludeFromSemantics: true,
              ),
            ),
            const SizedBox(height: 18),
            Tooltip(
              message: en ? 'Open source licenses' : '开源许可',
              child: TextButton(
                onPressed: () => showLicensePage(
                  context: context,
                  applicationName: _ui(context, '星巡 AI 智能运维'),
                  applicationIcon: const Image(
                    image: _logo,
                    width: 48,
                    height: 48,
                  ),
                ),
                style: TextButton.styleFrom(
                  foregroundColor: secondary,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 24),
                  visualDensity: VisualDensity.standard,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: label.copyWith(fontSize: 11, letterSpacing: 0),
                ),
                child: Text(platform),
              ),
            ),
            const SizedBox(height: 2),
            Text(
              name,
              style: TextStyle(
                color: title,
                fontSize: 30,
                height: 1.2,
                fontWeight: FontWeight.w700,
                letterSpacing: en ? -.9 : 0,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              en
                  ? 'Manage servers, files and terminals with AI assistance.'
                  : '集中管理服务器、文件和终端，让 AI 协助日常运维。',
              textAlign: TextAlign.center,
              style: TextStyle(color: secondary, fontSize: 13.5, height: 1.48),
            ),
            const SizedBox(height: 29),
            Wrap(
              spacing: 13,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                link(en ? 'Visit website' : '访问项目网站', _website, primary: true),
                link(en ? 'Source code' : '源代码', _source),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
