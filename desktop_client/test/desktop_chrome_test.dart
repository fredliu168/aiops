import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

class DesktopApi extends ServerApi {
  DesktopApi(ServerProfile profile) : super(profile, '00' * 32);

  @override
  Future<bool> checkHealth() async => true;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async =>
      switch (op['op']) {
        'serverstatus' => <String, dynamic>{
          'host': 'demo',
          'kernel': '6.1',
          'uptime': 60,
          'load': ['0.1', '0.1', '0.1'],
          'memory': 1,
          'available': 1,
          'disk': 1,
          'diskUsed': 0,
        },
        'shell' => <String, dynamic>{'stdout': ''},
        'home' || 'page' => <String, dynamic>{
          'entries': <dynamic>[],
          'workspace': '',
          'home_label': '/data',
        },
        _ => <String, dynamic>{},
      };
}

Future<void> openDesktop(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  const profile = ServerProfile(
    id: 'test',
    name: '测试服务器',
    origin: 'http://localhost',
    rememberSecret: true,
  );
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
    'ui.desktop': true,
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(
    XingxunDesktopApp(createApi: (p, _) => DesktopApi(p)),
  );
  await tester.pumpAndSettle();
  await openServersFromDesktop(tester);
  await tester.tap(find.byTooltip('点击连接管理'));
  for (var i = 0; i < 4; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
}

bool _isWindow(Widget widget) =>
    widget.key is ValueKey<String> &&
    (widget.key! as ValueKey<String>).value.startsWith('desktop-window-');

/// 当前可见的窗口（最小化后会被 offstage 过滤掉）。
Finder windowContent() => find.byWidgetPredicate(_isWindow);

/// 连最小化（offstage）的窗口一起找。
Finder allWindows() => find.byWidgetPredicate(_isWindow, skipOffstage: false);

void main() {
  testWidgets('浏览器窗口的描边位于 WebKit 后方，避免挡住点击和滚动', (tester) async {
    await openDesktop(tester);
    await tester.tap(find.byKey(const ValueKey('dock-browser')));
    await tester.pump();
    await tester.pump();
    final browser = find.byType(BrowserPanel);
    expect(browser, findsOneWidget);
    final frame = find
        .ancestor(of: browser, matching: find.byType(Material))
        .first;
    expect(tester.widget<Material>(frame).borderOnForeground, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('桌面菜单栏仅显示应用图标，点击图标可进入设置', (tester) async {
    await openDesktop(tester);
    final menu = find.byTooltip('应用菜单');
    expect(menu, findsOneWidget);
    expect(find.text('星巡 AI 智能运维'), findsNothing);
    expect(
      find.descendant(
        of: menu,
        matching: find.image(const AssetImage('assets/app_icon.png')),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: menu, matching: find.byIcon(Icons.arrow_drop_down)),
      findsNothing,
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('系统设置'));
    await tester.pumpAndSettle();
    expect(find.text('桌面与外观'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('鼠标移到交通灯上才显示 × − +', (tester) async {
    await openDesktop(tester);
    expect(windowContent(), findsWidgets);

    // 未悬停时没有符号。
    expect(find.text('×'), findsNothing);
    expect(find.text('−'), findsNothing);
    expect(find.text('+'), findsNothing);

    // 悬停到「最大化」按钮上，三个符号一起出现。
    final maximize = find.byTooltip('最大化').first;
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: Offset.zero);
    addTearDown(gesture.removePointer);
    await gesture.moveTo(tester.getCenter(maximize));
    await tester.pumpAndSettle();

    expect(find.text('×'), findsOneWidget);
    expect(find.text('−'), findsOneWidget);
    expect(find.text('+'), findsOneWidget);

    // 移开就隐藏。
    await gesture.moveTo(const Offset(700, 860));
    await tester.pumpAndSettle();
    expect(find.text('×'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('点击桌面空白处最小化所有窗口', (tester) async {
    await openDesktop(tester);
    expect(windowContent(), findsWidgets, reason: '窗口最初可见');

    // 点窗口之间的空白（Dock 上方）。
    await tester.tapAt(const Offset(1380, 620));
    await tester.pumpAndSettle();

    // 最小化后窗口内容变成 offstage，默认 finder 不再命中。
    expect(windowContent(), findsNothing, reason: '点击桌面应最小化所有窗口');
    // 但窗口仍然存在，可以从 Dock 恢复。
    expect(allWindows(), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('概览改名为 Monitor', (tester) async {
    await openDesktop(tester);
    expect(find.text('概览'), findsNothing);
    // 桌面模式里 Dock 图标用 tooltip 显示名称。
    expect(find.byTooltip('Monitor'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
