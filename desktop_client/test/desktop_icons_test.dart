import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

final _servers = find.byKey(const ValueKey('desktop-servers'));
final _calendar = find.byKey(const ValueKey('desktop-calendar'));
final _surface = find.byKey(const ValueKey('desktop-surface'));
final _serverWindow = find.byKey(const ValueKey('desktop-window-0'));
final _calendarWindow = find.byKey(const ValueKey('calendar-window'));

Future<void> _launch(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({'ui.wallpaper': 'dusk'});
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
}

Future<void> _relaunch(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pumpAndSettle();
  SharedPreferences.resetStatic();
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
}

Future<void> _move(WidgetTester tester, Finder item, Offset delta) async {
  await tester.dragFrom(
    tester.getCenter(item),
    delta,
    kind: PointerDeviceKind.mouse,
  );
  await tester.pumpAndSettle();
}

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });

  testWidgets('启动只显示桌面，图标和 Dock 恢复同一服务器窗口', (tester) async {
    Color? indicatorColor() {
      final indicator = tester.widget<Container>(
        find.byKey(const ValueKey('dock-indicator-servers')),
      );
      return (indicator.decoration as BoxDecoration).color;
    }

    await _launch(tester);
    expect(_servers.hitTestable(), findsOneWidget);
    expect(_calendar.hitTestable(), findsOneWidget);
    expect(_serverWindow, findsNothing);
    expect(find.text('我的服务器'), findsOneWidget);
    expect(frontDesktopSection.value, isNull);
    expect(indicatorColor(), Colors.transparent);

    await openServersFromDesktop(tester);
    expect(_serverWindow, findsOneWidget);
    expect(frontDesktopSection.value, 'servers');
    expect(indicatorColor(), isNot(Colors.transparent));
    await tester.tap(find.byTooltip('最小化'));
    await tester.pumpAndSettle();
    expect(_serverWindow, findsNothing);
    expect(indicatorColor(), Colors.transparent);
    await openServersFromDesktop(tester);
    expect(_serverWindow, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('dock-servers')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('desktop-window-1')), findsNothing);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(frontDesktopSection.value, isNull);
    expect(_servers.hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('放大字体和切换英文后仍能显示图标，忽略无效坐标', (tester) async {
    await _launch(tester);
    final server = tester.getRect(_servers);
    final card = tester.getRect(_calendar);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ui.language', 'en');
    await prefs.setStringList('ui.desktop.position.servers', ['NaN', '1']);
    await prefs.setStringList('ui.desktop.position.calendar', ['2', '-1']);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _relaunch(tester);
    expect(tester.getRect(_servers), server);
    expect(tester.getRect(_calendar), card);
    final label = tester.getRect(find.text('My servers'));
    expect(label.intersect(server), label);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('两项可独立拖动，重启和缩放后仍能点击', (tester) async {
    await _launch(tester);
    final initialServer = tester.getTopLeft(_servers);
    final initialCard = tester.getTopLeft(_calendar);
    const serverDelta = Offset(212, 133);
    const cardDelta = Offset(-280, 226);
    await _move(tester, _servers, serverDelta);
    expect(tester.getTopLeft(_calendar), initialCard);
    await _move(tester, _calendar, cardDelta);
    expect(_calendarWindow, findsNothing);
    expect(_serverWindow, findsNothing);

    void verifyPositions() {
      expect(
        tester.getTopLeft(_servers),
        offsetMoreOrLessEquals(initialServer + serverDelta),
      );
      expect(
        tester.getTopLeft(_calendar),
        offsetMoreOrLessEquals(initialCard + cardDelta),
      );
    }

    verifyPositions();
    await _relaunch(tester);
    verifyPositions();
    tester.view.physicalSize = const Size(680, 455);
    await tester.pumpAndSettle();
    final surface = tester.getRect(_surface);
    for (final item in [_servers, _calendar]) {
      final bounds = tester.getRect(item);
      expect(bounds.intersect(surface), bounds);
    }
    expect(
      tester.getRect(_servers).overlaps(tester.getRect(_calendar)),
      isFalse,
    );
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    verifyPositions();
    await tester.tap(_calendar);
    await tester.pumpAndSettle();
    expect(_calendarWindow, findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await openServersFromDesktop(tester);
    expect(_serverWindow, findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('边界和重叠自动避让，右键还原位置保留壁纸', (tester) async {
    await _launch(tester);
    final initialServer = tester.getTopLeft(_servers);
    final initialCard = tester.getTopLeft(_calendar);
    await _move(tester, _calendar, const Offset(-1800, 960));
    expect(tester.getBottomLeft(_calendar), tester.getBottomLeft(_surface));
    await _move(
      tester,
      _servers,
      tester.getCenter(_calendar) - tester.getCenter(_servers),
    );
    expect(
      tester.getRect(_servers).overlaps(tester.getRect(_calendar)),
      isFalse,
    );
    expect(_servers.hitTestable(), findsOneWidget);
    expect(_calendar.hitTestable(), findsOneWidget);
    expect(_serverWindow, findsNothing);
    expect(_calendarWindow, findsNothing);
    await tester.tapAt(tester.getCenter(_surface), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('还原图标位置'));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_servers), initialServer);
    expect(tester.getTopLeft(_calendar), initialCard);
    await _relaunch(tester);
    expect(tester.getTopLeft(_servers), initialServer);
    expect(tester.getTopLeft(_calendar), initialCard);
    expect(
      (await SharedPreferences.getInstance()).getString('ui.wallpaper'),
      'dusk',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
