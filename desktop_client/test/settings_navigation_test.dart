import 'dart:convert';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

const _server = ServerProfile(
  id: 'local',
  name: '测试服务器',
  origin: 'https://example.invalid/ops',
  rememberSecret: true,
);

class _SettingsApi extends Fake implements ServerApi {
  _SettingsApi({this.online = false});
  final bool online;
  @override
  ServerProfile get profile => _server;
  @override
  late final portMappings = PortMappings(this);
  final queries = <String>[];

  @override
  Future<bool> checkHealth() async => online;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    final name = op['op'] as String;
    if (name == 'shell' || name == 'mcpkeystatus') queries.add(name);
    return switch (name) {
      'shell' => {'code': 0, 'stdout': ''},
      'mcpkeystatus' => {'configured': false},
      'home' || 'page' => {'entries': <dynamic>[]},
      _ => <String, dynamic>{},
    };
  }

  @override
  void close() {}
}

Future<void> _launch(
  WidgetTester tester, {
  Size size = const Size(1280, 800),
  Map<String, Object> preferences = const {},
  _SettingsApi? api,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    ...preferences,
    if (api != null)
      'xingxun.desktop.servers.v1': jsonEncode([_server.toJson()]),
  });
  await tester.pumpWidget(
    XingxunDesktopApp(createApi: (_, _) => api ?? _SettingsApi()),
  );
  await tester.pumpAndSettle();
}

Future<void> _select(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });
  final sidebar = find.byKey(const ValueKey('settings-sidebar'));
  final tabs = find.byKey(const ValueKey('settings-tabs'));
  final appearance = find.byKey(const ValueKey('settings-appearance'));

  testWidgets('窄窗口通过顶部标签切换设置，放大后侧栏保留当前页面', (tester) async {
    await _launch(tester, size: const Size(540, 470));
    await _select(tester, find.byTooltip('桌面与外观'));
    expect(tabs, findsOneWidget);
    expect(sidebar, findsNothing);
    expect(find.text('暮色山丘'), findsOneWidget);
    await _select(tester, find.byKey(const ValueKey('settings-general')));
    expect(find.text('界面语言'), findsOneWidget);
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    expect(sidebar, findsOneWidget);
    expect(tabs, findsNothing);
    expect(find.text('界面语言'), findsOneWidget);
    await _select(tester, find.byKey(const ValueKey('settings-about')));
    expect(find.text('访问项目网站'), findsOneWidget);
    await _select(tester, appearance);
    expect(find.text('暮色山丘'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('Dock 齿轮默认显示离线 MCP 地址，切换外观后可返回', (tester) async {
    await _launch(tester, api: _SettingsApi());
    await _select(tester, find.byKey(const ValueKey('dock-system')));
    final endpoint = find.text('https://example.invalid/ops/mcp');
    expect(sidebar, findsOneWidget);
    expect(endpoint, findsOneWidget);
    await _select(tester, appearance);
    expect(endpoint, findsNothing);
    expect(find.text('暮色山丘'), findsOneWidget);
    await _select(tester, find.byKey(const ValueKey('settings-mcp')));
    expect(endpoint, findsOneWidget);
    expect(find.text('复制地址').hitTestable(), findsOneWidget);
    expect(find.text('生成访问密钥'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('无需连接运维服务器即可绑定本机组网进程', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    await _launch(tester);
    await _select(tester, find.byTooltip('桌面与外观'));
    await _select(tester, find.byKey(const ValueKey('settings-lan')));
    expect(find.text('本机控制码'), findsOneWidget);
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    expect(find.text('打开组网工具目录'), windows ? findsOneWidget : findsNothing);
    expect(
      find.textContaining('Install.cmd'),
      windows ? findsOneWidget : findsNothing,
    );
    expect(
      find.textContaining('PanelKey.cmd'),
      windows ? findsOneWidget : findsNothing,
    );
    expect(
      find.textContaining('panel-key'),
      windows ? findsNothing : findsOneWidget,
    );
    tester.view.physicalSize = const Size(540, 470);
    await tester.pumpAndSettle();
    await _select(tester, find.text('绑定本机'));
    expect(find.text('请输入 64 位十六进制控制码'), findsOneWidget);
    await _select(tester, appearance);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  }, variant: platforms);

  testWidgets('独立端口映射页管理多条规则，不触发 SSH 查询', (tester) async {
    final api = _SettingsApi(online: true);
    FlutterSecureStorage.setMockInitialValues({'server-key-local': 'test'});
    await _launch(tester, api: api);
    await openServersFromDesktop(tester);
    await _select(tester, find.byTooltip('点击连接管理'));
    await _select(tester, find.byTooltip('桌面与外观'));
    await _select(tester, find.byKey(const ValueKey('settings-mappings')));
    expect(find.text('映射列表'), findsOneWidget);
    await _select(tester, find.text('添加'));
    await _select(tester, find.text('保存'));
    expect(find.text('51235'), findsOneWidget);
    expect(find.text('127.0.0.1'), findsOneWidget);
    await _select(tester, find.byKey(const ValueKey('mapping-menu-51235')));
    await _select(tester, find.text('创建副本'));
    await tester.enterText(find.byType(TextFormField).at(1), '51236');
    await _select(tester, find.text('保存'));
    expect(api.portMappings.rules, {51235: 22, 51236: 22});
    await _select(tester, find.byKey(const ValueKey('mapping-menu-51235')));
    await _select(tester, find.text('编辑').hitTestable().last);
    await tester.enterText(find.byType(TextFormField).first, 'my ssh');
    await _select(tester, find.text('保存'));
    expect(find.text('my ssh'), findsOneWidget);
    await _select(tester, find.byKey(const ValueKey('mapping-menu-51235')));
    await _select(tester, find.text('删除').hitTestable().last);
    await _select(tester, find.text('删除').hitTestable().last);
    expect(api.portMappings.rules.length, 1);
    expect(api.queries, isEmpty);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('已连接时仅首次打开 MCP 和端口页查询对应的服务器状态', (tester) async {
    final api = _SettingsApi(online: true);
    FlutterSecureStorage.setMockInitialValues({'server-key-local': 'test'});
    await _launch(tester, api: api);
    await openServersFromDesktop(tester);
    await _select(tester, find.byTooltip('点击连接管理'));
    await _select(tester, find.byTooltip('桌面与外观'));
    await _select(tester, find.byKey(const ValueKey('settings-general')));
    expect(api.queries, isEmpty);
    final mcp = find.byKey(const ValueKey('settings-mcp'));
    final ports = find.byKey(const ValueKey('settings-ports'));
    await _select(tester, mcp);
    expect(api.queries, ['mcpkeystatus']);
    await _select(tester, ports);
    expect(api.queries, contains('shell'));
    final count = api.queries.length;
    await _select(tester, mcp);
    await _select(tester, ports);
    expect(api.queries, hasLength(count));
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('恢复默认只还原壁纸和窗口配色，保留两个桌面图标的布局', (tester) async {
    const positions = {
      'ui.desktop.position.servers': ['0.2', '0.3'],
      'ui.desktop.position.calendar': ['0.7', '0.6'],
    };
    await _launch(
      tester,
      preferences: {...positions, 'ui.wallpaper': 'dusk', 'ui.dark': true},
    );
    final servers = find.byKey(const ValueKey('desktop-servers'));
    final calendar = find.byKey(const ValueKey('desktop-calendar'));
    final serverRect = tester.getRect(servers);
    final calendarRect = tester.getRect(calendar);
    await _select(tester, find.byTooltip('桌面与外观'));
    await _select(tester, find.text('恢复默认'));
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    await _select(tester, find.text('完成'));
    expect(tester.getRect(servers), serverRect);
    expect(tester.getRect(calendar), calendarRect);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('ui.wallpaper'), isNull);
    expect(prefs.getBool('ui.dark'), isFalse);
    for (final entry in positions.entries) {
      expect(prefs.getStringList(entry.key), entry.value);
    }
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
