import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor;
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('本地双击 Python 文件以高亮窗口编辑，拖拽和缩放保留内容', (tester) async {
    final root = Directory.systemTemp.createTempSync('local-code-');
    addTearDown(() => root.deleteSync(recursive: true));
    File('${root.path}/hello.py').writeAsStringSync('print(42)');
    File('${root.path}/second.py').writeAsStringSync('print(7)');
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
    final barriers = find.byType(ModalBarrier).evaluate().length;
    await tester.tap(name);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tap(name);
    await waitFor(find.byType(CodeEditor));
    await tester.pump(const Duration(milliseconds: 400));
    CodeEditor editor() => tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor().readOnly, !Platform.isMacOS);
    expect(editor().style!.codeTheme!.languages.keys, contains('python'));
    expect(find.text('保存'), Platform.isMacOS ? findsOneWidget : findsNothing);
    if (Platform.isMacOS) {
      final save = tester
          .widget<FileCodeEditorWindow>(find.byType(FileCodeEditorWindow))
          .onSave!;
      final file = File('${root.path}/hello.py');
      await tester.runAsync(() async {
        await save('print(43)', false);
        expect(file.readAsStringSync(), 'print(43)');
        await save('print(42)', false);
        file.writeAsStringSync('print(99)');
        await expectLater(save('print(11)', false), throwsStateError);
        expect(file.readAsStringSync(), 'print(99)');
      });
      await tester.pump();
    }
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
    // Dragging a maximized corner starts at the current bounds.
    await tester.tap(find.byTooltip('最大化').last);
    await tester.pump();
    final full = tester.getRect(frame);
    await tester.dragFrom(
      full.bottomRight - const Offset(3, 3),
      const Offset(-150, -200),
    );
    await tester.pump();
    final smaller = tester.getRect(frame);
    expect(smaller.topLeft, full.topLeft);
    expect(smaller.width, lessThan(full.width));
    expect(smaller.height, lessThan(full.height));
    expect(find.byTooltip('还原'), findsNothing);
    await tester.tap(find.byTooltip('最大化').last);
    await tester.pump();
    final title = find.byKey(const ValueKey('file-window-title'));
    await tester.drag(title, const Offset(60, 180));
    await tester.pump();
    expect(tester.getSize(frame).width, closeTo(smaller.width, 0.001));
    expect(tester.getSize(frame).height, closeTo(smaller.height, 0.001));
    expect(tester.getRect(frame).top, greaterThan(full.top));
    expect(find.byType(ModalBarrier).evaluate().length, barriers);
    final second = find.widgetWithText(ListTile, 'second.py');
    await tester.tap(second);
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tap(second);
    await waitFor(
      find.byWidgetPredicate(
        (w) => w is FileCodeEditorWindow && w.name == 'second.py',
      ),
    );
    await tester.pump();
    expect(find.byType(CodeEditor), findsNWidgets(2));
    final firstRect = tester.getRect(frame.first);
    final secondRect = tester.getRect(frame.last);
    expect(firstRect.overlaps(secondRect), isTrue);
    expect(firstRect, isNot(secondRect));
    // Move the upper window aside and bring the lower one to the front.
    await tester.drag(title.last, const Offset(-100, -100));
    await tester.pump();
    await tester.tapAt(firstRect.bottomRight - const Offset(32, 12));
    await tester.pump();
    expect(
      tester
          .widget<FileCodeEditorWindow>(find.byType(FileCodeEditorWindow).last)
          .name,
      'hello.py',
    );
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pump();
    expect(editor().controller!.text, 'print(7)');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pump();
    expect(find.byType(CodeEditor), findsNothing);
    await tester.tap(name);
    await tester.pump();
    await tester.tap(second);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitFor(
      find.byWidgetPredicate(
        (w) => w is FileCodeEditorWindow && w.name == 'second.py',
      ),
    );
    expect(find.byType(CodeEditor), findsNWidgets(2));
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('关闭').last);
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant({TargetPlatform.macOS}));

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

    // 将大小列拉到最宽，缩窄窗口时仍应给名称和日期留出空间。
    double left(String text) => tester.getTopLeft(find.text(text)).dx;
    final before = left('大小');
    final sizeHeader = find.ancestor(
      of: find.text('大小'),
      matching: find.byType(InkWell),
    );
    await tester.dragFrom(
      tester.getRect(sizeHeader).centerLeft,
      const Offset(-800, 0),
    );
    await tester.pump();
    expect(left('大小'), lessThan(before));
    expect(left('大小') - left('名称'), greaterThan(80));
    expect(left('5 B'), closeTo(left('大小'), .01));
    final adjusted = left('大小');
    final kindWidth = left('修改时间') - left('类型');
    await tester.tap(find.byTooltip('侧边栏'));
    await tester.pump();
    expect(left('修改时间') - left('类型'), lessThan(kindWidth));
    await tester.tap(find.byTooltip('侧边栏'));
    await tester.pump();
    expect(left('大小'), closeTo(adjusted, .01));

    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(440, 380));
    await tester.pump();
    expect(find.text('类型'), findsNothing);
    expect(find.text('名称'), findsOneWidget);
    expect(left('大小') - left('名称'), greaterThan(80));
    expect(left('修改时间'), greaterThan(left('大小')));
    expect(left('5 B'), closeTo(left('大小'), .01));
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
