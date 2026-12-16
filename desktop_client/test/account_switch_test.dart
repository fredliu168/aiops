import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

class _AccountApi extends Fake implements ServerApi {
  _AccountApi({
    this.role = 'admin',
    this.expiresIn = 3600,
    this.logout,
    this.legacy = false,
  });

  final String role;
  final int expiresIn;
  final bool legacy;
  bool valid = true;
  final Completer<bool>? logout;
  final session = 'a' * 64;
  final requests = <Map<String, Object?>>[];

  @override
  final profile = const ServerProfile(
    id: 'test',
    name: '测试服务器',
    origin: 'https://example.com',
    rememberSecret: true,
  );

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    switch (operation['op']) {
      case 'serverstatus':
        return <String, dynamic>{};
      case 'home':
      case 'page':
        return {'entries': [], 'workspace': '', 'home_label': '/data'};
      case 'shell':
        return {'code': 0, 'stdout': ''};
      case 'admin':
        if (legacy) throw StateError('请求格式无效');
        final request = operation['request'] as Map<String, Object?>;
        requests.add(request);
        if (request['action'] == 'login') {
          return {
            'session': session,
            'username': 'alice',
            'role': role,
            'expires_in': expiresIn,
          };
        }
        if (request['session'] != session) throw StateError('无效会话');
        return switch (request['action']) {
          'session' =>
            valid
                ? {'username': 'alice', 'role': role}
                : throw StateError('无效会话'),
          'logout' => logout?.future ?? true,
          'executions' => [
            {'action': 'login', 'created': 1760000000, 'status': 'completed'},
          ],
          _ => throw StateError('未知管理员请求'),
        };
      default:
        throw StateError('未知操作 ${operation['op']}');
    }
  }
}

Future<void> _connect(
  WidgetTester tester,
  _AccountApi api,
  bool desktop,
) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([api.profile.toJson()]),
    'ui.desktop': desktop,
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(XingxunDesktopApp(createApi: (_, _) => api));
  await tester.pumpAndSettle();
  if (desktop) await openServersFromDesktop(tester);
  await tester.tap(find.byTooltip('点击连接管理'));
  await tester.pumpAndSettle();
  expect(find.text('普通用户'), findsOneWidget);
  expect(api.requests, isEmpty);
}

Future<void> _choose(WidgetTester tester, String label) async {
  await tester.tap(find.byTooltip('应用菜单'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

Future<void> _login(
  WidgetTester tester,
  _AccountApi api, {
  bool enter = false,
  bool desktop = true,
}) async {
  await _connect(tester, api, desktop);
  await _choose(tester, '切换管理员账号');
  expect(find.text('服务器管理员登录'), findsOneWidget);
  final fields = find.descendant(
    of: find.byType(MacDialog),
    matching: find.byType(TextField),
  );
  expect(fields, findsNWidgets(2));
  expect(tester.widget<TextField>(fields.last).obscureText, isTrue);
  await tester.enterText(fields.first, 'alice');
  await tester.enterText(fields.last, 'test-password');
  if (enter) {
    await tester.testTextInput.receiveAction(TextInputAction.done);
  } else {
    await tester.tap(find.text('登录'));
  }
  await tester.pumpAndSettle();
  expect(api.requests.where((r) => r['action'] == 'login').single, {
    'action': 'login',
    'username': 'alice',
    'password': 'test-password',
  });
}

void main() {
  testWidgets('macOS 应用菜单支持密码回车登录管理员并切回普通用户', (tester) async {
    final api = _AccountApi();
    await _login(tester, api, enter: true);
    expect(find.text('服务器管理员登录'), findsNothing);
    expect(find.text('管理员 · alice'), findsOneWidget);
    await _choose(tester, '切换普通用户');
    expect(api.requests.last, {'action': 'logout', 'session': api.session});
    expect(find.text('普通用户'), findsOneWidget);
    expect(find.text('管理员 · alice'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('服务端返回非管理员角色时不能提升权限', (tester) async {
    final api = _AccountApi(role: 'user');
    await _login(tester, api);
    expect(find.text('服务器管理员登录'), findsOneWidget);
    expect(api.requests.last['action'], 'logout');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('管理员 · alice'), findsNothing);
    expect(find.text('普通用户'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('旧版服务端明确提示升级，清空密码并保留普通连接', (tester) async {
    final api = _AccountApi(legacy: true);
    await _connect(tester, api, true);
    await tester.tap(find.byTooltip('切换账号'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('切换管理员账号'));
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(MacDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, 'alice');
    await tester.enterText(fields.last, 'test-password');
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请升级服务端'), findsOneWidget);
    expect(tester.widget<TextField>(fields.last).controller!.text, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('普通用户'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('恢复前台时撤销失效会话并隐藏已打开的操作记录', (tester) async {
    final api = _AccountApi();
    await _login(tester, api);
    await _choose(tester, '操作记录');
    expect(find.text('已完成'), findsOneWidget);
    api.valid = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('已完成'), findsNothing);
    expect(find.text('普通用户'), findsOneWidget);
    expect(api.requests.last['action'], 'logout');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('标准模式登录后用当前管理员会话读取操作记录', (tester) async {
    final api = _AccountApi();
    await _login(tester, api, desktop: false);
    expect(find.text('管理员 · alice'), findsOneWidget);
    await _choose(tester, '操作记录');
    expect(api.requests.last, {'action': 'executions', 'session': api.session});
    expect(find.byType(MacDialog), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('管理员会话到期后自动恢复普通用户', (tester) async {
    final api = _AccountApi(expiresIn: 5);
    await _login(tester, api);
    expect(find.text('管理员 · alice'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(api.requests.last, {'action': 'logout', 'session': api.session});
    expect(find.text('普通用户'), findsOneWidget);
    expect(find.text('管理员 · alice'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('退出时立即撤销本地权限，服务端注销失败也保持普通用户', (tester) async {
    final logout = Completer<bool>();
    final api = _AccountApi(logout: logout);
    await _login(tester, api);
    expect(find.text('管理员 · alice'), findsOneWidget);
    await _choose(tester, '切换普通用户');
    expect(api.requests.last, {'action': 'logout', 'session': api.session});
    expect(find.text('普通用户'), findsOneWidget);
    logout.completeError(StateError('网络中断'));
    await tester.pumpAndSettle();
    expect(find.text('普通用户'), findsOneWidget);
    expect(find.text('管理员 · alice'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
