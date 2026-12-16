import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class _Api extends Fake implements ServerApi {
  @override
  Future<bool> checkHealth() async => true;
  @override
  void close() {}
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async => <String, dynamic>{};
}

void main() {
  testWidgets('深色英文桌面的小窗口可滚动查看关于页并返回桌面', (tester) async {
    tester.view.physicalSize = const Size(660, 380);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'ui.language': 'en',
      'ui.dark': true,
      'ui.desktop': true,
    });
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Application menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('About'));
    await tester.pumpAndSettle();

    final window = find.byKey(const ValueKey('about-window'));
    final frame = tester.getRect(window);
    expect(frame.width, lessThan(660));
    expect(frame.height, lessThan(380));
    expect(Theme.of(tester.element(window)).brightness, Brightness.dark);
    expect(find.text('Xingxun'), findsNWidgets(2));
    await tester.ensureVisible(find.text('Source code'));
    await tester.pumpAndSettle();
    expect(find.text('Source code').hitTestable(), findsOneWidget);
    expect(find.text('Visit website').hitTestable(), findsOneWidget);
    await tester.tap(
      find.descendant(of: window, matching: find.byTooltip('Close')),
    );
    await tester.pumpAndSettle();
    expect(window, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('标准模式使用新版应用图标，点击可打开应用菜单', (tester) async {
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
    });
    FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
    await tester.pumpWidget(
      MaterialApp(home: DesktopHome(createApi: (_, _) => _Api())),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final logo = find.byWidgetPredicate(
      (w) =>
          w is Image &&
          w.image is AssetImage &&
          (w.image as AssetImage).assetName == 'assets/app_icon.png',
    );
    expect(logo, findsOneWidget);
    // 之前的通用图标不应再出现在顶部栏。
    expect(find.byIcon(Icons.auto_awesome), findsNothing);
    await tester.tap(logo);
    await tester.pumpAndSettle();
    expect(find.text('关于'), findsOneWidget);
    await tester.tap(find.text('关于'));
    await tester.pumpAndSettle();
    final window = find.byKey(const ValueKey('about-window'));
    final normal = tester.getRect(window);
    expect(normal.size, const Size(680, 422));
    expect(find.text('访问项目网站'), findsOneWidget);
    expect(find.text('源代码'), findsOneWidget);
    expect(find.byTooltip('开源许可'), findsOneWidget);
    expect(find.text('星巡'), findsNWidgets(2));
    final header = tester.getCenter(find.text('星巡').first);
    expect(header.dx, closeTo(normal.center.dx, 1));
    expect(header.dy - normal.top, closeTo(22, 1));
    final lights = ['关闭', '最小化', '最大化'];
    for (var i = 0; i < lights.length; i++) {
      final point = tester.getCenter(find.byTooltip(lights[i]));
      expect(point.dx - normal.left, 22 + i * 20);
      expect(point.dy - normal.top, closeTo(22, 1));
    }
    expect(logo, findsNWidgets(2));
    await tester.dragFrom(header, const Offset(58, 40));
    await tester.pumpAndSettle();
    expect(tester.getRect(window).left, greaterThan(normal.left));
    await tester.tap(find.byTooltip('最大化'));
    await tester.pumpAndSettle();
    expect(tester.getSize(window).width, greaterThan(normal.width));
    await tester.tap(find.byTooltip('还原窗口'));
    await tester.pumpAndSettle();
    expect(tester.getRect(window), normal);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(window, findsNothing);
    expect(logo, findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
