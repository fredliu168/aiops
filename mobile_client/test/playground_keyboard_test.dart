import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/main.dart';

void main() {
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  final input = find.byType(TextField);
  const draft = '检查负载\n查看磁盘';

  Future<void> start(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Console(chat: true, api: null))),
    );
    await tester.enterText(input, draft);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
  }

  Future<void> expectDraft(WidgetTester tester) async {
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(tester.widget<TextField>(input).controller!.text, draft);
  }

  testWidgets('Playground 点空白或收起键盘按钮保留多行草稿，重新打开可发送', (tester) async {
    await start(tester);
    await tester.tapAt(
      tester.getCenter(find.byType(Console)) - const Offset(80, 0),
    );
    await expectDraft(tester);
    await tester.tap(input);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.tap(find.byTooltip('收起键盘'));
    await expectDraft(tester);
    await tester.tap(input);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(tester.widget<TextField>(input).controller!.text, isEmpty);
    expect(find.textContaining('离线示例'), findsOneWidget);
  }, variant: ios);

  testWidgets('Playground 拖动未满一屏的对话也能收起键盘并保留草稿', (tester) async {
    await start(tester);
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    await tester.enterText(input, draft);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.drag(find.byType(ListView), const Offset(0, 90));
    await expectDraft(tester);
    expect(find.textContaining('离线示例'), findsOneWidget);
  }, variant: ios);
}
