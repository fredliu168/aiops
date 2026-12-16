import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

void main() {
  testWidgets('Dock 拖动排序后重启保留顺序', (tester) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({'ui.desktop': true});
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey('dock-servers'));
    final target = find.byKey(const ValueKey('dock-files'));
    final gesture = await tester.startGesture(tester.getCenter(first));
    await gesture.moveBy(const Offset(12, 0));
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.moveTo(tester.getCenter(target));
    await tester.pump(const Duration(milliseconds: 400));
    await gesture.up();
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    final order = prefs.getStringList('ui.dockOrder')!;
    expect(order.first, isNot('servers'));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.byKey(ValueKey('dock-${order.first}'))).dx,
      lessThan(tester.getTopLeft(first).dx),
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('桌面支持多窗口、拖动和缩放', (tester) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({'ui.desktop': true});
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    await openServersFromDesktop(tester);
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('window-title-0')),
        matching: find.byIcon(Icons.add),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('window-title-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('window-title-1')), findsOneWidget);
    final title = find.byKey(const ValueKey('window-title-1'));
    final before = tester.getTopLeft(title);
    await tester.dragFrom(tester.getCenter(title), const Offset(70, 25));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(title).dx, greaterThan(before.dx));
    final handle = find.byKey(const ValueKey('resize-1-1.0-1.0'));
    final previous = tester.getBottomRight(handle);
    await tester.dragFrom(tester.getCenter(handle), const Offset(-100, -60));
    await tester.pumpAndSettle();
    expect(tester.getBottomRight(handle).dx, lessThan(previous.dx));
    expect(find.byKey(const ValueKey('window-title-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('window-title-1')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Windows 切换壁纸、语言、深色窗口并在重启后同步标题栏', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const channel = MethodChannel('xingxun/window');
    final messenger = tester.binding.defaultBinaryMessenger;
    final frameModes = <bool>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'setDarkMode');
      frameModes.add(call.arguments as bool);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    expect(frameModes, [false]);
    await tester.tap(find.byTooltip('桌面与外观'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('暮色山丘'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(
      (await SharedPreferences.getInstance()).getString('ui.wallpaper'),
      'dusk',
    );
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(frameModes, [false, true]);
    await tester.tap(find.text('通用设置'));
    await tester.pumpAndSettle();
    expect(find.text('请先连接服务器'), findsOneWidget);
    await tester.ensureVisible(find.text('English'));
    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    expect(find.text('Server version'), findsOneWidget);
    expect(
      Theme.of(tester.element(find.text('Done'))).brightness,
      Brightness.dark,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    expect(frameModes, [false, true, true]);
    expect(find.byTooltip('My servers'), findsWidgets);
    await tester.tap(find.byTooltip('Desktop & Appearance'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Dusk'), findsOneWidget);
    expect(
      Theme.of(tester.element(find.text('Settings'))).brightness,
      Brightness.dark,
    );
    await tester.pumpWidget(const SizedBox());
  });
}
