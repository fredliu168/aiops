import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor;
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('本地双击 Python 文件以高亮只读窗口预览，拖拽和缩放保留内容', (tester) async {
    final root = Directory.systemTemp.createTempSync('local-code-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/hello.py').writeAsStringSync('print(42)');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: root.path,
            remoteCount: 0,
            onDirectoryChanged: (_) {},
            onUpload: (_) async {},
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 30 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(finder, findsOneWidget);
    }

    final name = find.text('hello.py');
    await waitFor(name);
    await tester.tap(name);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tap(name);
    await waitFor(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 400));
    CodeEditor editor() => tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor().readOnly, isTrue);
    expect(editor().style!.codeTheme!.languages.keys, contains('python'));
    expect(find.text('保存'), findsNothing);
    final frame = find.byKey(const ValueKey('file-window-frame'));
    final start = tester.getRect(frame);
    await tester.dragFrom(
      start.bottomRight - const Offset(4, 4),
      const Offset(-120, -80),
    );
    await tester.pump();
    final resized = tester.getRect(frame);
    expect(resized.width, lessThan(start.width));
    expect(resized.height, lessThan(start.height));
    await tester.tap(find.byTooltip('最大化').last);
    await tester.pump();
    expect(tester.getSize(frame).width, greaterThan(resized.width));
    await tester.tap(find.byTooltip('还原'));
    await tester.pump();
    expect(tester.getRect(frame), resized);
    await tester.tap(find.byTooltip('放大字号'));
    await tester.pump();
    expect(editor().style!.fontSize, greaterThan(13.5));
    await tester.tap(find.text('110%'));
    await tester.pump();
    expect(editor().style!.fontSize, 13.5);
    await tester.tap(find.byTooltip('缩小字号'));
    await tester.pump();
    expect(editor().style!.fontSize, lessThan(13.5));
    expect(editor().controller!.text, 'print(42)');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('本地浏览面板列出目录内容并能进入子目录', (tester) async {
    final root = Directory.systemTemp.createTempSync('local-browse-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/note.txt').writeAsStringSync('hello');
    Directory('${root.path}/photos').createSync();

    var changed = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: root.path,
            remoteCount: 0,
            onDirectoryChanged: changed.add,
            onUpload: (_) async {},
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    // 真实文件 IO，需要让事件循环跑起来。
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }

    expect(find.text('note.txt'), findsOneWidget);
    expect(find.text('photos'), findsOneWidget);
    expect(find.text('本地文件'), findsWidgets);
    expect(find.text(root.path), findsWidgets);

    for (final label in ['名称', '大小', '类型', '修改时间']) {
      expect(find.text(label), findsOneWidget);
    }
    double position(String name) => tester.getTopLeft(find.text(name)).dy;
    expect(position('note.txt'), lessThan(position('photos')));
    await tester.tap(find.text('名称'));
    await tester.pump();
    expect(position('photos'), lessThan(position('note.txt')));
    await tester.tap(find.byTooltip('侧边栏'));
    await tester.pump();
    expect(find.text('选择目录…'), findsNothing);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(440, 380));
    await tester.pump();
    expect(find.text('类型'), findsNothing);
    expect(find.text('名称'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 点目录进入下一层。
    await tester.tap(find.text('photos'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    expect(changed.last, '${root.path}${Platform.pathSeparator}photos');
    expect(find.text('这个目录是空的'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('选中本地文件后可以上传，远程条目数决定下载按钮', (tester) async {
    final root = Directory.systemTemp.createTempSync('local-upload-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/a.txt').writeAsStringSync('a');

    final uploaded = <List<String>>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: root.path,
            remoteCount: 2,
            onDirectoryChanged: (_) {},
            onUpload: (paths) async => uploaded.add(paths),
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }

    await tester.tap(find.text('a.txt'));
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.tap(find.text('上传到远程'));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    expect(uploaded, hasLength(1));
    expect(uploaded.single.single, endsWith('a.txt'));

    // 远程没有选中项时，下载按钮不可用。
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: root.path,
            remoteCount: 0,
            onDirectoryChanged: (_) {},
            onUpload: (_) async {},
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    await tester.pump();
    final download = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, '远程文件下载到此'),
    );
    expect(download.onPressed, isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('权限不足的目录给出可读提示', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: '/definitely/not/a/real/path',
            remoteCount: 0,
            onDirectoryChanged: (_) {},
            onUpload: (_) async {},
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    expect(find.textContaining('无法读取'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
