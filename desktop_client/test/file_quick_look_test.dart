import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot;

class _QuickLookApi extends CrossWindowApi {
  final downloads = <String>[];

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'thumbnail') throw StateError('请求格式无效');
    if (op['op'] == 'transfer') {
      downloads.add((op['file'] as Map)['path'] as String);
      throw StateError('连接已断开');
    }
    if (op['op'] != 'home') return super.call(op, prefix: prefix);
    return {
      'workspace': '',
      'home_label': '/data',
      'entries': <Map<String, dynamic>>[
        {'kind': 'dir', 'name': 'folder.jpg'},
        {'kind': 'link', 'name': 'link.jpg'},
        for (final name in ['c.jpg', 'b.txt', 'a.PNG', '../bad.png'])
          {'kind': 'file', 'name': name, 'bytes': 42},
      ],
    };
  }
}

final _preview = find.byKey(const Key('file-quick-look'));

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });

  testWidgets('空格快速预览按列表顺序切换图片，关闭后恢复列表焦点与选择', (tester) async {
    final api = _QuickLookApi();
    await boot(tester, api);
    await tester.tap(find.text('a.PNG'));
    await tester.pumpAndSettle();
    await _key(tester, LogicalKeyboardKey.space);
    expect(_preview, findsOneWidget);
    expect(find.byType(ImageBrowserPanel), findsNothing);
    expect(find.text('1 / 2'), findsOneWidget);
    expect(find.text('/data/a.PNG'), findsOneWidget);
    expect(api.downloads, ['a.PNG']);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(find.text('/data/c.jpg'), findsOneWidget);
    expect(api.downloads, ['a.PNG', 'c.jpg']);
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(find.text('/data/a.PNG'), findsOneWidget);
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.space);
    expect(_preview, findsNothing);
    expect(find.text('已选 1 项'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.space);
    expect(find.text('/data/a.PNG'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.escape);
    expect(_preview, findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('非图片、组合键与搜索框中的空格不打开快速预览', (tester) async {
    final api = _QuickLookApi();
    await boot(tester, api);
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    await _key(tester, LogicalKeyboardKey.space);
    expect(_preview, findsNothing);
    await tester.tap(find.text('a.PNG'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await _key(tester, LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(_preview, findsNothing);
    final query = find.widgetWithText(TextField, '文件名，支持 * 和 ?');
    if (query.evaluate().isEmpty) {
      await tester.tap(find.byTooltip('查找文件'));
      await tester.pumpAndSettle();
    }
    await tester.tap(query);
    await tester.pumpAndSettle();
    await _key(tester, LogicalKeyboardKey.space);
    expect(tester.widget<TextField>(query).focusNode!.hasFocus, isTrue);
    expect(_preview, findsNothing);
    expect(api.downloads, isEmpty);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('本地快速预览解码图片并排除同后缀目录', (tester) async {
    final dir = Directory.systemTemp.createTempSync('local-quick-look-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('assets/macos-icons/pdf.png').copySync('${dir.path}/image.png');
    Directory('${dir.path}/folder.png').createSync();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: dir.path,
            remoteCount: 0,
            onDirectoryChanged: (_) {},
            onUpload: (_) async {},
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    final image = find.text('image.png');
    await _waitFor(tester, () => image.evaluate().isNotEmpty);
    await tester.tap(image);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    final raw = find.descendant(of: _preview, matching: find.byType(RawImage));
    await _waitFor(
      tester,
      () =>
          raw.evaluate().isNotEmpty &&
          tester.widget<RawImage>(raw).image != null,
    );
    expect(find.text('1 / 1'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.escape);
    expect(_preview, findsNothing);
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail('等待本地文件加载超时');
}
