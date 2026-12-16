import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_chrome_test.dart' show DesktopApi;
import 'support/desktop.dart';

const _profilesKey = 'xingxun.desktop.servers.v1';

Future<void> _openServers(WidgetTester tester, {ServerProfile? server}) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    'ui.desktop': true,
    _profilesKey: jsonEncode([if (server != null) server.toJson()]),
  });
  FlutterSecureStorage.setMockInitialValues({
    if (server != null) 'server-key-${server.id}': 'ab' * 32,
  });
  await tester.pumpWidget(
    XingxunDesktopApp(createApi: (p, _) => DesktopApi(p)),
  );
  await tester.pumpAndSettle();
  await openServersFromDesktop(tester);
}

void main() {
  final dialog = find.byType(MacDialog);
  final fields = find.descendant(of: dialog, matching: find.byType(TextField));

  testWidgets('通过更多操作编辑服务器时回填字段，取消后不改变配置和保存的密钥', (tester) async {
    const server = ServerProfile(
      id: 'edit',
      name: '生产服务器',
      origin: 'https://prod.example:9443/api',
      rememberSecret: true,
    );
    await _openServers(tester, server: server);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑服务器'));
    await tester.pumpAndSettle();
    expect(dialog, findsOneWidget);
    expect(
      tester.widgetList<TextField>(fields).map((f) => f.controller!.text),
      [server.name, server.origin, 'ab' * 32],
    );
    expect(tester.widget<TextField>(fields.last).obscureText, isTrue);

    await tester.enterText(fields.first, '未保存的修改');
    await tester.enterText(fields.last, 'cd' * 32);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(find.text(server.name), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString(_profilesKey)!), [server.toJson()]);
    expect(
      await const FlutterSecureStorage().read(key: 'server-key-edit'),
      'ab' * 32,
    );
  });

  testWidgets('编辑保存保留服务器 ID 和证书设置，更新本机密钥', (tester) async {
    const server = ServerProfile(
      id: 'editing',
      name: '测试服务器',
      origin: 'https://server.example',
      caCertPath: 'private-ca.pem',
    );
    await _openServers(tester, server: server);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑服务器'));
    await tester.pumpAndSettle();
    expect(find.text('private-ca.pem'), findsOneWidget);
    await tester.enterText(fields.first, '新名称');
    await tester.enterText(fields.last, 'ef' * 32);
    await tester.tap(find.text('在本机安全存储中保存密钥'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存服务器'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString(_profilesKey)!), [
      {...server.toJson(), 'name': '新名称', 'rememberSecret': true},
    ]);
    expect(
      await const FlutterSecureStorage().read(key: 'server-key-editing'),
      'ef' * 32,
    );
  });

  Future<void> openSmallDialog(WidgetTester tester) async {
    await _openServers(tester);
    await tester.tap(find.text('添加服务器'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(520, 390);
    await tester.pumpAndSettle();
    expect(fields, findsNWidgets(3));
  }

  Future<void> scrollToTlsOptions(WidgetTester tester) async {
    await tester.pumpAndSettle();
    final tls = find.textContaining('TLS 设置');
    await tester.ensureVisible(tls);
    await tester.pumpAndSettle();
    await tester.tap(tls);
    await tester.pumpAndSettle();
    final verify = find.text('忽略 HTTPS 证书验证');
    await tester.ensureVisible(verify);
    await tester.pumpAndSettle();
    expect(verify.hitTestable(), findsOneWidget);
  }

  testWidgets('小窗口下从 TLS 选项保存无效地址时能看到地址错误提示', (tester) async {
    await openSmallDialog(tester);
    await tester.enterText(fields.at(1), 'missing-scheme.example');
    await scrollToTlsOptions(tester);
    await tester.tap(find.text('保存服务器'));
    await tester.pumpAndSettle();
    expect(dialog, findsOneWidget);
    final viewport = tester.getRect(
      find.descendant(of: dialog, matching: find.byType(SingleChildScrollView)),
    );
    final error = tester.getRect(find.textContaining('请填写完整的服务器 URL'));
    expect(error.top, greaterThanOrEqualTo(viewport.top));
    expect(error.bottom, lessThanOrEqualTo(viewport.bottom));
  });

  testWidgets('小窗口展开 TLS 设置时保留操作按钮并能完成添加', (tester) async {
    await openSmallDialog(tester);
    for (final (i, value) in [
      '测试环境',
      'https://test.example/',
      'aa' * 32,
    ].indexed) {
      await tester.ensureVisible(fields.at(i));
      await tester.enterText(fields.at(i), value);
    }
    await scrollToTlsOptions(tester);
    expect(find.text('取消').hitTestable(), findsOneWidget);
    await tester.tap(find.text('保存服务器'));
    await tester.pumpAndSettle();
    expect(dialog, findsNothing);
    expect(find.text('测试环境'), findsOneWidget);
    expect(find.text('https://test.example'), findsOneWidget);
  });
}
