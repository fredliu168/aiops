import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:xingxun_desktop/main.dart';

Future<void> pumpEditor(
  WidgetTester tester, {
  required String initial,
  required Future<void> Function(String text, bool append) onSave,
}) async {
  tester.view.physicalSize = const Size(1200, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: FileCodeEditorWindow(
          name: 'app.conf',
          path: '/data/app.conf',
          initialText: initial,
          onSave: onSave,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> pressSave(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('编辑器左侧显示行号，⌘S 触发保存', (tester) async {
    final saved = <String>[];
    await pumpEditor(
      tester,
      initial: 'server {\n  listen 80;\n}\n',
      onSave: (text, append) async => saved.add(text),
    );

    expect(find.byType(DefaultCodeLineNumber), findsOneWidget);
    expect(find.text('app.conf'), findsOneWidget);
    expect(find.text(' *'), findsNothing);

    await pressSave(tester);
    expect(saved, hasLength(1));
    expect(saved.single, contains('listen 80'));
    // 未修改时保存不应出现星号。
    expect(find.text(' *'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('修改后标题加星号，保存后星号消失', (tester) async {
    final saved = <String>[];
    await pumpEditor(
      tester,
      initial: 'unchanged\n',
      onSave: (text, append) async => saved.add(text),
    );

    // 点一下编辑区拿到焦点，再用退格键改内容（re_editor 的退格是快捷键动作）。
    await tester.tap(find.byType(CodeEditor));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(find.text(' *'), findsOneWidget);
    expect(find.textContaining('未保存'), findsWidgets);

    await pressSave(tester);
    expect(saved.single, 'unchanged');
    expect(find.text(' *'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('放弃未保存的修改时会提示', (tester) async {
    await pumpEditor(tester, initial: 'a\n', onSave: (text, append) async {});
    await tester.tap(find.byType(CodeEditor));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(find.text(' *'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    expect(find.text(' *'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
