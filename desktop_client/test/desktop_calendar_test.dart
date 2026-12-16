import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

Future<void> _openDesktop(
  WidgetTester tester,
  Size size, {
  bool dark = false,
  String language = 'zh',
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    'ui.desktop': true,
    'ui.dark': dark,
    'ui.language': language,
  });
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
  await openServersFromDesktop(tester);
}

void main() {
  final tile = find.byKey(const ValueKey('desktop-calendar'));
  final calendar = find.byKey(const ValueKey('calendar-window'));
  final servers = find.byKey(const ValueKey('desktop-window-0'));

  testWidgets('离线点击日历卡片保留当前窗口，点击桌面空白处仍可最小化', (tester) async {
    await _openDesktop(tester, const Size(1440, 900));
    final surface = tester.getRect(
      find.byKey(const ValueKey('desktop-surface')),
    );
    final initial = tester.getRect(servers);
    final card = tester.getRect(tile);
    expect(card.size, const Size(137, 146));
    expect(card.overlaps(initial), isFalse);
    expect(calendar, findsNothing);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: calendar, matching: find.text('日历')),
      findsOneWidget,
    );
    expect(servers, findsOneWidget);
    await tester.tap(
      find.descendant(of: calendar, matching: find.byTooltip('关闭')),
    );
    await tester.pumpAndSettle();
    expect(calendar, findsNothing);
    expect(tester.getRect(servers), initial);

    await tester.tapAt(surface.bottomRight - const Offset(32, 32));
    await tester.pumpAndSettle();
    expect(servers, findsNothing);
    expect(tile.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('英文深色桌面窗口最大化后可从顶栏时钟打开日历', (tester) async {
    const size = Size(1000, 700);
    await _openDesktop(tester, size, dark: true, language: 'en');
    await tester.tap(
      find.descendant(of: servers, matching: find.byTooltip('Maximize')),
    );
    await tester.pumpAndSettle();
    expect(tile.hitTestable(), findsNothing);

    await tester.tap(find.byKey(const ValueKey('calendar-clock')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: calendar, matching: find.text('Calendar')),
      findsOneWidget,
    );
    expect(Theme.of(tester.element(calendar)).brightness, Brightness.dark);
    final bounds = tester.getRect(calendar);
    expect(bounds.intersect(Offset.zero & size), bounds);
    await tester.tap(
      find.descendant(of: calendar, matching: find.byTooltip('Close')),
    );
    await tester.pumpAndSettle();
    expect(calendar, findsNothing);
    expect(
      find.descendant(of: servers, matching: find.byTooltip('Restore window')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
