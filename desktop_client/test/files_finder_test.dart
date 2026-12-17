import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'files_cross_window_test.dart' show boot, filesWindows, windowId;

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.windows,
    TargetPlatform.macOS,
  });
  testWidgets('文件窗口工具栏和窗体按钮同排，列表紧凑且路径位于底部', (tester) async {
    await boot(tester);
    final window = filesWindows();
    final close = find.descendant(of: window, matching: find.byTooltip('关闭'));
    final list = find.byTooltip('列表视图');
    final surface = find.byKey(const ValueKey('file-blank-surface'));
    final path = find.widgetWithText(TextButton, '/data');
    expect(tester.getCenter(close).dy, closeTo(tester.getCenter(list).dy, 1));
    expect(tester.getRect(surface).left - tester.getRect(window).left, 206);
    expect(
      tester.getCenter(path).dy,
      greaterThan(tester.getRect(surface).bottom),
    );
    for (final label in ['名称', '大小', '类型', '修改时间']) {
      expect(find.text(label), findsOneWidget);
    }
    final first = find.widgetWithText(ListTile, 'alpha');
    final second = find.widgetWithText(ListTile, 'beta');
    expect(tester.getSize(first).height, 20);
    expect(
      tester.widget<ListTile>(first).tileColor,
      isNot(tester.widget<ListTile>(second).tileColor),
    );
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(first).selected, isTrue);
    expect(
      tester.widget<ListTile>(first).selectedTileColor,
      const Color(0xff3862ed),
    );
    await tester.tap(find.byTooltip('目录树'));
    await tester.pumpAndSettle();
    expect(find.text('个人收藏'), findsNothing);
    expect(tester.getRect(surface).left, tester.getRect(window).left);
    expect(tester.widget<ListTile>(first).selected, isTrue);
    await tester.tap(
      find.descendant(of: first, matching: find.byTooltip('打开')),
    );
    await tester.pumpAndSettle();
    expect(find.text('此目录为空'), findsOneWidget);
    expect(
      find.descendant(of: window, matching: find.byType(Checkbox)),
      findsNothing,
    );
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('紧凑窗口保留路径、搜索、侧栏导航和排序', (tester) async {
    await boot(tester);
    final handle = find.byKey(
      ValueKey('resize-${windowId(tester, 0)}-1.0-1.0'),
    );
    await tester.dragFrom(tester.getCenter(handle), const Offset(-300, -212));
    await tester.pumpAndSettle();
    expect(tester.getSize(filesWindows()).width, lessThan(730));
    expect(find.text('个人收藏'), findsOneWidget);
    expect(find.text('3 个项目'), findsOneWidget);
    expect(find.text('读写权限'), findsNothing);
    expect(find.byTooltip('图标视图').hitTestable(), findsOneWidget);

    await tester.tap(find.byTooltip('排序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('降序'));
    await tester.pumpAndSettle();
    double top(String name) =>
        tester.getTopLeft(find.widgetWithText(ListTile, name)).dy;
    expect(top('x.txt'), lessThan(top('beta')));

    await tester.tap(find.byTooltip('查找文件'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, '文件名，支持 * 和 ?');
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(field, findsNothing);

    await tester.tap(find.byTooltip('转到目录'));
    await tester.pumpAndSettle();
    final path = find.widgetWithText(TextField, '转到目录');
    await tester.enterText(path, '/beta');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(path, findsNothing);
    expect(find.widgetWithText(TextButton, 'beta'), findsOneWidget);
    expect(find.text('2 个项目'), findsOneWidget);

    await tester.tap(find.text('全部文件'));
    await tester.pumpAndSettle();
    expect(find.text('3 个项目'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('箭头进入目录，切换视图和缩到最小窗口保留选中状态', (tester) async {
    await boot(tester);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'beta'),
        matching: find.byTooltip('打开'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('b.txt'), findsOneWidget);
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.byTooltip('图标视图'));
    await tester.pumpAndSettle();
    final handle = find.byKey(
      ValueKey('resize-${windowId(tester, 0)}-1.0-1.0'),
    );
    await tester.dragFrom(tester.getCenter(handle), const Offset(-640, -430));
    await tester.pumpAndSettle();
    expect(tester.getSize(filesWindows()), const Size(420, 280));
    expect(find.text('个人收藏'), findsNothing);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byTooltip('下载所选').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('列表视图'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, 'b.txt'), findsOneWidget);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
