import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

Future<void> _openApp(
  WidgetTester tester,
  Size size, {
  bool desktop = true,
  bool dark = false,
  String language = 'zh',
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    'ui.desktop': desktop,
    'ui.dark': dark,
    'ui.language': language,
  });
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
  if (desktop) await openServersFromDesktop(tester);
}

void main() {
  final tile = find.byKey(const ValueKey('desktop-calendar'));
  final calendar = find.byKey(const ValueKey('calendar-window'));
  final dock = find.byKey(const ValueKey('dock-calendar'));
  final clock = find.byKey(const ValueKey('calendar-clock'));
  final servers = find.byKey(const ValueKey('desktop-window-0'));

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Finder control(Finder window, String name) =>
      find.descendant(of: window, matching: find.byTooltip(name));

  Future<Finder> selectNextMonth(WidgetTester tester) async {
    final today = tester
        .widget<LunarCalendar>(find.byType(LunarCalendar))
        .today;
    final next = DateTime(today.year, today.month + 1);
    final heading = find.text('${next.year}年${next.month}月');
    await tap(tester, control(calendar, '下个月'));
    expect(heading, findsOneWidget);
    return heading;
  }

  testWidgets('离线点击日历卡片保留当前窗口，点击桌面空白处仍可最小化', (tester) async {
    await _openApp(tester, const Size(1440, 900));
    final surface = tester.getRect(
      find.byKey(const ValueKey('desktop-surface')),
    );
    final initial = tester.getRect(servers);
    final card = tester.getRect(tile);
    expect(card.size, const Size(137, 146));
    expect(card.overlaps(initial), isFalse);
    expect(calendar, findsNothing);
    expect(dock, findsNothing);

    await tester.tap(tile);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: calendar, matching: find.text('日历')),
      findsOneWidget,
    );
    expect(servers, findsOneWidget);
    expect(dock.hitTestable(), findsOneWidget);
    await tester.tap(
      find.descendant(of: calendar, matching: find.byTooltip('关闭')),
    );
    await tester.pumpAndSettle();
    expect(calendar, findsNothing);
    expect(dock, findsNothing);
    expect(tester.getRect(servers), initial);

    await tester.tapAt(surface.bottomRight - const Offset(32, 32));
    await tester.pumpAndSettle();
    expect(servers, findsNothing);
    expect(tile.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('日历打开时仍可操作其他窗口和 Dock，点时钟置前保留月份', (tester) async {
    await _openApp(tester, const Size(1440, 900));
    await tap(tester, tile);
    final heading = await selectNextMonth(tester);

    // 第一次点击就能操作后面的窗口。最大化后日历仍在，只是被遮住。
    await tap(tester, control(servers, '最大化'));
    expect(control(servers, '还原窗口'), findsOneWidget);
    expect(calendar, findsOneWidget);
    expect(control(calendar, '下个月').hitTestable(), findsNothing);
    await tap(tester, clock);
    expect(calendar, findsOneWidget);
    expect(heading, findsOneWidget);
    expect(control(calendar, '下个月').hitTestable(), findsOneWidget);

    await tap(tester, find.byKey(const ValueKey('dock-servers')));
    expect(frontDesktopSection.value, 'servers');
    expect(calendar, findsOneWidget);
    expect(control(calendar, '下个月').hitTestable(), findsNothing);
    await tap(tester, dock);
    expect(find.byType(LunarCalendar), findsOneWidget);
    expect(heading, findsOneWidget);
    expect(control(calendar, '下个月').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('日历可独立移动、最大化和最小化，卡片和时钟恢复同一窗口', (tester) async {
    await _openApp(tester, const Size(1440, 900));
    final surface = tester.getRect(
      find.byKey(const ValueKey('desktop-surface')),
    );
    final original = tester.getRect(servers);
    await tap(tester, clock);
    final initial = tester.getRect(calendar);
    final title = find.descendant(of: calendar, matching: find.text('日历'));
    await tester.dragFrom(tester.getCenter(title), const Offset(90, 60));
    await tester.pumpAndSettle();
    final moved = tester.getRect(calendar);
    expect(moved.topLeft, isNot(initial.topLeft));
    expect(moved.size, initial.size);
    await tap(tester, control(calendar, '最大化'));
    expect(tester.getRect(calendar), surface);
    await tap(tester, control(calendar, '还原窗口'));
    expect(tester.getRect(calendar), moved);
    final addServer = Focus.of(tester.element(find.text('添加服务器')));
    expect(addServer.canRequestFocus, isFalse);
    await tester.tap(control(calendar, '最小化'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));
    final moving = tester.getRect(calendar);
    expect(moving.width, inExclusiveRange(0, moved.width));
    final dockCenter = tester.getCenter(dock);
    expect(moving.center.dx, inExclusiveRange(moved.center.dx, dockCenter.dx));
    expect(moving.center.dy, inExclusiveRange(moved.center.dy, dockCenter.dy));
    await tester.pumpAndSettle();
    expect(calendar, findsNothing);
    expect(tester.getRect(servers), original);
    expect(addServer.canRequestFocus, isTrue);
    await tap(tester, tile);
    expect(tester.getRect(calendar), moved);

    await tester.tapAt(surface.bottomRight - const Offset(32, 32));
    await tester.pumpAndSettle();
    expect(calendar, findsNothing);
    expect(servers, findsNothing);
    await tap(tester, clock);
    expect(tester.getRect(calendar), moved);
    expect(servers, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄屏日历最小化后可从 Dock 恢复同一月份，退出后图标消失', (tester) async {
    await _openApp(tester, const Size(540, 800));
    final player = registerMediaPlayer(
      'demo.mp4',
      onRestore: () {},
      onHide: () {},
      onClose: () {},
    );
    addTearDown(player.dispose);
    await tap(tester, clock);
    final heading = await selectNextMonth(tester);
    final today = tester
        .widget<LunarCalendar>(find.byType(LunarCalendar))
        .today;
    expect(
      find.descendant(of: dock, matching: find.text('${today.day}')),
      findsOneWidget,
    );
    await tap(tester, control(calendar, '最小化'));
    expect(calendar, findsNothing);
    expect(dock.hitTestable(), findsOneWidget);
    expect(
      find.byKey(const ValueKey('dock-indicator-calendar')),
      findsOneWidget,
    );
    expect(find.byTooltip('demo.mp4').hitTestable(), findsOneWidget);
    await tap(tester, dock);
    expect(heading, findsOneWidget);
    expect(find.byType(LunarCalendar), findsOneWidget);
    await tap(tester, control(calendar, '关闭'));
    expect(dock, findsNothing);
    expect(find.byTooltip('demo.mp4').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Dock 隐藏日历保留图标，退出时移除日历和图标', (tester) async {
    await _openApp(tester, const Size(1280, 800));
    await tap(tester, clock);
    final heading = await selectNextMonth(tester);

    Future<void> choose(String action) async {
      await tester.tap(dock, buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tap(tester, find.text(action).hitTestable());
    }

    await choose('隐藏');
    expect(calendar, findsNothing);
    expect(dock.hitTestable(), findsOneWidget);
    await tap(tester, dock);
    expect(heading, findsOneWidget);
    await choose('退出');
    expect(find.byType(LunarCalendar, skipOffstage: false), findsNothing);
    expect(dock, findsNothing);
    expect(servers, findsOneWidget);
    await tap(tester, clock);
    expect(dock, findsOneWidget);
    expect(heading, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('侧栏模式下打开日历后可以操作原页面，时钟恢复月份，关闭只移除日历', (tester) async {
    await _openApp(tester, const Size(1280, 800), desktop: false);
    await tap(tester, clock);
    expect(dock, findsNothing);
    final heading = await selectNextMonth(tester);

    await tap(tester, find.byTooltip('收起侧边栏'));
    expect(find.byTooltip('展开侧边栏'), findsOneWidget);
    expect(calendar, findsOneWidget);
    final settings = find.byKey(const ValueKey('settings-window'));
    await tap(tester, find.text('系统设置'));
    expect(settings, findsOneWidget);
    await tap(tester, find.descendant(of: settings, matching: find.text('完成')));
    expect(settings, findsNothing);
    expect(heading, findsOneWidget);

    await tap(tester, control(calendar, '最小化'));
    expect(calendar, findsNothing);
    await tap(tester, clock);
    expect(heading, findsOneWidget);
    await tap(tester, control(calendar, '关闭'));
    expect(calendar, findsNothing);
    expect(find.byTooltip('展开侧边栏').hitTestable(), findsOneWidget);
    expect(find.text('添加服务器').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('英文深色桌面窗口最大化后可从顶栏时钟打开日历', (tester) async {
    const size = Size(1000, 700);
    await _openApp(tester, size, dark: true, language: 'en');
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
    expect(control(dock, 'Calendar'), findsOneWidget);
    final bounds = tester.getRect(calendar);
    expect(bounds.intersect(Offset.zero & size), bounds);
    await tester.tap(
      find.descendant(of: calendar, matching: find.byTooltip('Close')),
    );
    await tester.pumpAndSettle();
    expect(calendar, findsNothing);
    expect(dock, findsNothing);
    expect(
      find.descendant(of: servers, matching: find.byTooltip('Restore window')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
