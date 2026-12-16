import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor;
import 'package:xingxun_desktop/main.dart';

import 'files_drag_menu_test.dart' show FilesApi, openFilesPanel;

const _name = 'a.txt';
const _draft = 'this is a draft';

Future<FilesApi> _edit(WidgetTester tester) async {
  final api = FilesApi();
  await openFilesPanel(tester, api, desktop: true);
  final menu = tester.widget<MacMenuButton<String>>(
    find.descendant(
      of: find.widgetWithText(ListTile, _name),
      matching: find.byType(MacMenuButton<String>),
    ),
  );
  menu.onSelected!('edit');
  await tester.pumpAndSettle();
  tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!.text = _draft;
  await tester.pumpAndSettle();
  expect(find.text(' *'), findsOneWidget);
  return api;
}

Future<void> _dock(WidgetTester tester, String title, String action) async {
  await tester.tap(
    find.byTooltip(title),
    buttons: kSecondaryButton,
    kind: PointerDeviceKind.mouse,
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text(action));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Dock 退出隐藏的编辑器时先确认，继续编辑恢复窗口和未保存的文本', (tester) async {
    final api = await _edit(tester);
    final editor = find.byType(FileCodeEditorWindow);
    final original = tester.state(editor);
    await _dock(tester, _name, '隐藏');
    expect(editor, findsNothing);
    expect(find.byTooltip(_name).hitTestable(), findsOneWidget);
    await _dock(tester, _name, '退出');
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    await tester.tap(find.text('继续编辑'));
    await tester.pumpAndSettle();
    expect(tester.state(editor), same(original));
    expect(
      tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!.text,
      _draft,
    );
    expect(find.text(' *'), findsOneWidget);
    await _dock(tester, _name, '退出');
    await tester.tap(find.text('放弃修改'));
    await tester.pumpAndSettle();
    expect(editor, findsNothing);
    expect(find.byTooltip(_name), findsNothing);
    expect(api.calls.where((entry) => entry['op'] == 'edit'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('退出文件管理后仍可从 Dock 恢复编辑器并保存', (tester) async {
    final api = await _edit(tester);
    await _dock(tester, _name, '隐藏');
    await _dock(tester, '文件管理', '退出');
    expect(find.byKey(const ValueKey('file-blank-surface')), findsNothing);
    await tester.tap(find.byTooltip(_name));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(FileCodeEditorWindow),
        matching: find.text('保存'),
      ),
    );
    await tester.pumpAndSettle();
    final saved = api.calls.where((entry) => entry['op'] == 'edit').single;
    expect(saved['path'], _name);
    expect(saved['text'], _draft);
    expect(find.text(' *'), findsNothing);
    await _dock(tester, _name, '退出');
    expect(find.byType(FileCodeEditorWindow), findsNothing);
    expect(find.byTooltip(_name), findsNothing);
    expect(find.text('放弃未保存的修改？'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
