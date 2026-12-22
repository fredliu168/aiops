import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor;
import 'package:re_highlight/languages/all.dart' show builtinAllLanguages;
import 'package:re_highlight/re_highlight.dart';
import 'package:xingxun_desktop/main.dart';

/// 1×1 透明 PNG，用于验证图片窗口。
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

void main() {
  test('codeModeFor 按扩展名选择语言，未知类型回落到纯文本', () {
    expect(codeModeFor('deploy.sql'), same(builtinAllLanguages['sql']));
    expect(codeModeFor('app.py'), same(builtinAllLanguages['python']));
    expect(codeModeFor('index.js'), same(builtinAllLanguages['javascript']));
    expect(codeModeFor('values.yaml'), same(builtinAllLanguages['yaml']));
    expect(codeModeFor('service.conf'), same(builtinAllLanguages['ini']));
    expect(codeModeFor('Dockerfile'), same(builtinAllLanguages['dockerfile']));
    expect(codeModeFor('Makefile'), same(builtinAllLanguages['makefile']));
    expect(
      codeModeFor('archive.tar.gz'),
      same(builtinAllLanguages['plaintext']),
    );
    expect(
      codeModeFor('script.unknown'),
      same(builtinAllLanguages['plaintext']),
    );
  });

  test('编辑器使用的语言键都能完成高亮', () {
    for (final name in ['deploy.sql', 'app.py', 'index.js', 'chart.yaml']) {
      final mode = codeModeFor(name);
      final key = (mode.name ?? 'code').toLowerCase();
      final highlight = Highlight()..registerLanguages({key: mode});
      expect(highlight.getLanguage(key), isNotNull, reason: name);
      expect(
        () => highlight.highlight(
          code: 'select a from b; // note\nprint(1)\n',
          language: key,
        ),
        returnsNormally,
        reason: name,
      );
    }
  });

  testWidgets('只读代码浮窗在鼠标只上报一次位移时也跟随标题栏拖动', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: FileCodeEditorWindow(
            name: 'hello.py',
            path: '/home/hello.py',
            initialText: 'print(42)',
            onSave: null,
          ),
        ),
      ),
    );
    final frame = find.byKey(const ValueKey('file-window-frame'));
    final title = find.byKey(const ValueKey('file-window-title'));
    final before = tester.getRect(frame);
    final mouse = await tester.startGesture(
      tester.getCenter(title),
      kind: PointerDeviceKind.mouse,
    );
    const delta = Offset(90, 60);
    await mouse.moveBy(delta);
    await mouse.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getRect(frame), before.shift(delta));
    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    expect(editor.readOnly, isTrue);
    expect(editor.style!.codeTheme!.languages.keys, contains('python'));
    expect(editor.controller!.text, 'print(42)');
  });

  testWidgets('code editor window opens in light mode and saves', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? saved;
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () async {
                  await showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => FileCodeEditorWindow(
                      name: 'deploy.sql',
                      path: '/srv/app/deploy.sql',
                      initialText: 'SELECT 1;',
                      onSave: (text, append) async {
                        saved = text;
                      },
                    ),
                  );
                  closed = true;
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // mac 窗体：左上角是关闭和最大化，标题居中，右上角是保存。
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(find.byTooltip('最大化'), findsOneWidget);
    expect(find.text('deploy.sql'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('/srv/app/deploy.sql'), findsOneWidget);
    // 默认明亮模式：此时按钮提示切换暗色。
    expect(find.byTooltip('切换暗色模式'), findsOneWidget);
    await tester.tap(find.byTooltip('切换暗色模式'));
    await tester.pump();
    expect(find.byTooltip('切换明亮模式'), findsOneWidget);
    await tester.tap(find.byTooltip('切换明亮模式'));
    await tester.pump();
    expect(find.byTooltip('切换暗色模式'), findsOneWidget);

    // 最大化后变为还原，再点回默认大小。
    await tester.tap(find.byTooltip('最大化'));
    await tester.pump();
    expect(find.byTooltip('还原'), findsOneWidget);
    await tester.tap(find.byTooltip('还原'));
    await tester.pump();
    expect(find.byTooltip('最大化'), findsOneWidget);

    // 未改动时保存，回传原始内容。
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(saved, 'SELECT 1;');

    await tester.tap(find.byTooltip('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(closed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('image window uses the same mac frame', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: FileImageWindow(
          name: 'logo.png',
          path: '/srv/app/logo.png',
          bytes: _png,
        ),
      ),
    );
    await tester.pump();
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(find.byTooltip('最大化'), findsOneWidget);
    expect(find.text('logo.png'), findsOneWidget);
    expect(find.text('/srv/app/logo.png'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('70 B'), findsOneWidget);
    await tester.tap(find.byTooltip('最大化'));
    await tester.pump();
    expect(find.byTooltip('还原'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsupported type shows a mac frame with a note', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      const MaterialApp(
        home: FileUnsupportedWindow(
          name: 'report.pdf',
          path: '/srv/app/report.pdf',
        ),
      ),
    );
    await tester.pump();
    expect(find.text('该类型不支持内置预览'), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(find.byTooltip('最大化'), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('append mode clears the editor and reports append on save', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? reported;
    bool? appended;
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () async {
                  await showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => FileCodeEditorWindow(
                      name: 'demo.conf',
                      path: '/etc/nginx/conf.d/demo.conf',
                      initialText: 'server {\n  listen 80;\n}',
                      allowAppend: true,
                      onSave: (text, append) async {
                        reported = text;
                        appended = append;
                      },
                    ),
                  );
                  closed = true;
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('追加模式'), findsOneWidget);
    await tester.tap(find.text('追加模式'));
    await tester.pump();
    expect(find.text('切换为追加模式？'), findsOneWidget);
    await tester.tap(find.text('切换'));
    await tester.pump();
    // 切换后按钮消失，标题栏显示追加模式状态。
    expect(find.text('追加模式'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(appended, isTrue);
    expect(reported, '');
    expect(closed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('config window shows a header field and closes after save', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? reported;
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () async {
                  await showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => FileCodeEditorWindow(
                      name: '新建 Nginx 配置',
                      path: '/etc/nginx/conf.d/demo.conf',
                      initialText: '',
                      mode: builtinAllLanguages['nginx'],
                      closeOnSave: true,
                      header: const TextField(
                        decoration: InputDecoration(labelText: '文件名'),
                      ),
                      onSave: (text, append) async {
                        reported = text;
                      },
                    ),
                  );
                  closed = true;
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('新建 Nginx 配置'), findsOneWidget);
    expect(find.text('文件名'), findsOneWidget);
    expect(find.byTooltip('关闭'), findsOneWidget);
    expect(find.byTooltip('最大化'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(reported, '');
    expect(closed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('⌘S 在焦点落到 ModalScope 后仍能保存', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? saved;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => FileCodeEditorWindow(
                    name: 'deploy.sql',
                    path: '/srv/app/deploy.sql',
                    initialText: 'SELECT 1;',
                    closeOnSave: true,
                    onSave: (text, append) async {
                      saved = text;
                    },
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 点到标题这类不可聚焦区域：焦点会落到 ModalScope，基于焦点的快捷键会失效。
    await tester.tap(find.text('deploy.sql'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump(const Duration(milliseconds: 200));
    expect(saved, 'SELECT 1;', reason: '焦点不在编辑区时 ⌘S 仍应保存');

    final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
    editor.controller!.text = 'SELECT 2;';
    await tester.pump();
    // Ctrl+S 同样可用（Windows / Linux）。
    saved = null;
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 200));
    expect(saved, 'SELECT 2;', reason: 'Ctrl+S 应保存后续修改');
    expect(find.byType(FileCodeEditorWindow), findsOneWidget);
    final title = find.byKey(const ValueKey('file-window-title'));
    final before = tester.getTopLeft(title);
    await tester.dragFrom(tester.getCenter(title), const Offset(40, 20));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(title).dx, greaterThan(before.dx));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Esc 关闭编辑窗口', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () async {
                  await showDialog<void>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => FileCodeEditorWindow(
                      name: 'a.conf',
                      path: '/etc/nginx/a.conf',
                      initialText: 'server {}\n',
                      onSave: (text, append) async {},
                    ),
                  );
                  closed = true;
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(closed, isTrue, reason: 'Esc 应关闭窗口');
    expect(tester.takeException(), isNull);
  });
}
