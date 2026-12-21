import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

Future<void> _launch(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    'ui.dockApps': <String>['music', 'remote-desktop'],
    'ui.desktop': true,
  });
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
}

// 图片可能仍在异步解码，等菜单和窗口动画结束即可。
Future<void> _animate(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _choose(WidgetTester tester, Finder icon, String command) async {
  await tester.tap(
    icon,
    buttons: kSecondaryButton,
    kind: PointerDeviceKind.mouse,
  );
  await _animate(tester);
  await tester.tap(find.text(command).hitTestable());
  await _animate(tester);
}

Color? _dot(WidgetTester tester, String section) {
  final dot = tester.widget<Container>(
    find.byKey(ValueKey('dock-indicator-$section')),
  );
  return (dot.decoration as BoxDecoration).color;
}

void main() {
  final servers = find.byKey(const ValueKey('dock-servers'));

  testWidgets('Dock 隐藏保留白点和搜索内容，退出后再次点击打开全新窗口', (tester) async {
    await _launch(tester);
    await _choose(tester, servers, '打开');
    final search = find.byType(TextField);
    await tester.enterText(search, 'demo.example');
    await _animate(tester);

    await _choose(tester, servers, '隐藏');
    expect(search, findsNothing);
    expect(_dot(tester, 'servers'), Colors.white);

    await tester.tap(servers);
    await _animate(tester);
    expect(tester.widget<TextField>(search).controller!.text, 'demo.example');
    await _choose(tester, servers, '退出');
    expect(search, findsNothing);
    expect(_dot(tester, 'servers'), Colors.transparent);

    await tester.tap(servers);
    await _animate(tester);
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);
    expect(_dot(tester, 'servers'), Colors.white);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('右键后台应用隐藏或退出同类窗口，不影响前台应用', (tester) async {
    await _launch(tester);
    await tester.tap(servers);
    await _animate(tester);
    await tester.tap(find.byTooltip('新建窗口'));
    await _animate(tester);
    final add = find.text('添加服务器');
    expect(add, findsNWidgets(2));
    await tester.tap(find.byKey(const ValueKey('dock-system')));
    await _animate(tester);
    expect(frontDesktopSection.value, 'system');

    await _choose(tester, servers, '隐藏');
    expect(add, findsNothing);
    expect(_dot(tester, 'servers'), Colors.white);
    expect(frontDesktopSection.value, 'system');

    await tester.tap(servers);
    await _animate(tester);
    expect(add, findsNWidgets(2));
    expect(frontDesktopSection.value, 'servers');
    await _choose(tester, servers, '隐藏');
    expect(frontDesktopSection.value, 'system');
    await _choose(tester, servers, '退出');
    expect(find.text('添加服务器', skipOffstage: false), findsNothing);
    expect(_dot(tester, 'servers'), Colors.transparent);
    expect(_dot(tester, 'system'), Colors.white);
    expect(frontDesktopSection.value, 'system');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Dock 隐藏图片浏览保留选择，退出关闭窗口并保留常驻图标', (tester) async {
    await _launch(tester);
    await tester.tap(servers);
    await _animate(tester);
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=',
    );
    final context = tester.element(
      find.byKey(const ValueKey('desktop-surface')),
    );
    for (final name in ['one.png', 'two.png']) {
      openImageFileWindow(context, name: name, path: '/$name', bytes: bytes);
      await _animate(tester);
    }
    final browser = find.byType(ImageBrowserPanel);
    final state = tester.state(browser);
    final icon = find.byKey(const ValueKey('dock-image-viewer'));
    expect(find.byTooltip('one.png'), findsNothing);
    expect(find.byTooltip('two.png'), findsNothing);
    await _choose(tester, icon, '隐藏');
    expect(browser, findsNothing);
    expect(_dot(tester, 'image-viewer'), Colors.white);
    expect(frontDesktopSection.value, 'servers');
    await tester.tap(icon);
    await _animate(tester);
    expect(tester.state(browser), same(state));
    expect(find.text('two.png'), findsOneWidget);

    await _choose(tester, icon, '退出');
    expect(icon, findsOneWidget);
    expect(state.mounted, isFalse);
    expect(_dot(tester, 'image-viewer'), Colors.transparent);
    expect(_dot(tester, 'servers'), Colors.white);
    expect(frontDesktopSection.value, 'servers');
    await tester.pumpWidget(const SizedBox());
  });
}
