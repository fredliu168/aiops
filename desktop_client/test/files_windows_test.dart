import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot, filesWindows;

Future<void> _shortcut(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  LogicalKeyboardKey modifier = LogicalKeyboardKey.controlLeft,
}) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

void main() {
  final windows = TargetPlatformVariant.only(TargetPlatform.windows);

  testWidgets('Windows 目录、搜索和重命名快捷键只对当前文件窗口生效', (tester) async {
    final api = CrossWindowApi();
    await boot(tester, api);
    final theme = Theme.of(tester.element(find.text('x.txt')));
    expect(theme.textTheme.bodyMedium!.fontFamily, 'Segoe UI');
    expect(
      theme.textTheme.bodyMedium!.fontFamilyFallback,
      contains('Microsoft YaHei UI'),
    );

    await tester.tap(find.text('x.txt'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    final rename = find.byKey(const ValueKey('file-rename-input'));
    expect(tester.widget<TextField>(rename).controller!.text, 'x.txt');
    await _shortcut(tester, LogicalKeyboardKey.keyA);
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(rename, findsNothing);
    await _shortcut(tester, LogicalKeyboardKey.keyA);
    expect(find.text('已选 3 项'), findsOneWidget);

    await _shortcut(tester, LogicalKeyboardKey.keyF);
    final query = find.widgetWithText(TextField, '文件名，支持 * 和 ?');
    expect(tester.widget<TextField>(query).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _shortcut(tester, LogicalKeyboardKey.keyL);
    final path = find.widgetWithText(TextField, '转到目录');
    expect(tester.widget<TextField>(path).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'beta'),
        matching: find.byTooltip('打开'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('b.txt'), findsOneWidget);
    api.calls.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.f5);
    await tester.pumpAndSettle();
    expect(api.calls.where((op) => op['op'] == 'home').single['path'], 'beta');
    await _shortcut(
      tester,
      LogicalKeyboardKey.arrowUp,
      modifier: LogicalKeyboardKey.altLeft,
    );
    expect(find.text('x.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);

  testWidgets('Windows Ctrl 框选和 Ctrl 单击保留或切换之前的选择', (tester) async {
    await boot(tester);
    await tester.tap(find.widgetWithText(ListTile, 'alpha'));
    await tester.pumpAndSettle();
    final last = tester.getRect(find.widgetWithText(ListTile, 'x.txt'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    final pointer = await tester.startGesture(
      Offset(last.left + 10, last.bottom + 45),
      kind: PointerDeviceKind.mouse,
    );
    await pointer.moveTo(last.center);
    await tester.pump();
    await pointer.up();
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, 'alpha'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('最大化')),
    );
    await tester.pumpAndSettle();
    expect(find.text('读写权限'), findsOneWidget);
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, 'x.txt')).selected,
      isTrue,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: windows);
}
