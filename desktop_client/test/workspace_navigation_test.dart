import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class NavigationApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  @override
  Future<bool> checkHealth() async => true;
  @override
  void close() {}
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async => switch (operation['op']) {
    'serverstatus' => <String, dynamic>{},
    'shell' => {'code': 0, 'stdout': ''},
    'playground_config' => {'model': '', 'models': []},
    'docker' => <dynamic>[],
    'home' => {'entries': [], 'workspace': '', 'home_label': '/home'},
    'page' => {
      'entries': operation['path'] == 'etc/nginx'
          ? [
              {'kind': 'file', 'name': 'nginx.conf'},
            ]
          : [],
    },
    _ => throw StateError('Unexpected operation $operation'),
  };
}

class AdministratorNavigationApi extends NavigationApi {
  @override
  ServerProfile get profile => const ServerProfile(id:'test',name:'test',origin:'https://localhost');
  String? username;
  final loadedModes = <bool>[];
  @override
  String? get adminUsername => username;
  @override
  String? get adminSession => username == null ? null : 'session';
  @override
  Future<dynamic> Function(Map<String, Object?>)? privilegedSave;
  @override
  Future<void> loginAdministrator(String username, String password) async {
    this.username = username;
  }

  @override
  Future<void> logoutAdministrator() async {
    username = null;
  }

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    if (operation['op'] == 'home') {
      loadedModes.add(username != null);
      return {
        'entries': [],
        'workspace': '',
        'home_label': username == null ? '/home/fred' : '/',
      };
    }
    return super.call(operation, prefix: prefix);
  }
}

void main() {
  testWidgets(
    'administrator login automatically reloads the root file manager',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const profile = ServerProfile(
        id: 'test',
        name: 'test',
        origin: 'https://localhost',
        rememberSecret: true,
      );
      SharedPreferences.setMockInitialValues({
        'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
      });
      FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
      final api = AdministratorNavigationApi();
      await tester.pumpWidget(
        MaterialApp(home: DesktopHome(createApi: (_, _) => api)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('点击连接管理'));
      await tester.pumpAndSettle();
      expect(api.loadedModes.last, isFalse);
      await tester.tap(find.byTooltip('应用菜单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('切换管理员账号'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(MacDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), 'admin');
      await tester.enterText(fields.at(1), 'test-password');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(api.loadedModes.last, isTrue);
      expect(api.username, 'admin');
      // The login route has been disposed; approvals must use the desktop context.
      final pending = api.privilegedSave!({
        'action': 'file_save', 'path': '/tmp/upload.bin', 'upload': true,
        'total': 12, 'sha256': 'a' * 64,
      });
      final cancelled = expectLater(pending, throwsStateError);
      await tester.pumpAndSettle();
      expect(find.text('确认管理员操作'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await cancelled;
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('saving a TLS exception reconnects the active server', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const profile = ServerProfile(
      id: 'test',
      name: '测试服务器',
      origin: 'https://localhost',
      rememberSecret: true,
    );
    SharedPreferences.setMockInitialValues({
      'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
    });
    FlutterSecureStorage.setMockInitialValues({
      'server-key-test': List.filled(64, 'a').join(),
    });
    final clients = <ServerProfile>[];
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopHome(
          createApi: (profile, _) {
            clients.add(profile);
            return NavigationApi();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('点击连接管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('服务器管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑服务器'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('高级 TLS 设置（可选）'));
    await tester.pumpAndSettle();
    final checkbox = find.text('忽略 HTTPS 证书验证');
    await tester.ensureVisible(checkbox);
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存服务器'));
    await tester.pumpAndSettle();
    expect(clients.map((client) => client.allowInvalidCertificate), [
      false,
      false,
      true,
      true,
    ]);
    expect(find.byTooltip('刷新目录树'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Playground draft survives repeated navigation to Nginx', (
    tester,
  ) async {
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
      MaterialApp(home: DesktopHome(createApi: (_, _) => NavigationApi())),
    );
    await tester.pumpAndSettle();
    Future<void> advancePage() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }

    await tester.tap(find.text('点击连接管理'));
    await advancePage();
    await tester.tap(find.text('Playground'));
    await advancePage();
    expect(find.text('返回服务器'), findsNothing);
    expect(find.textContaining('本地客户端加密连接'), findsNothing);
    await tester.enterText(find.byType(TextField), '未发送的草稿');
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.text('Nginx 配置'));
      await advancePage();
      expect(tester.takeException(), isNull);
      expect(find.text('nginx.conf'), findsOneWidget);
      await tester.tap(find.text('Playground'));
      await advancePage();
      expect(find.text('未发送的草稿'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('File management page drops the page banner', (tester) async {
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
      MaterialApp(home: DesktopHome(createApi: (_, _) => NavigationApi())),
    );
    await tester.pumpAndSettle();
    Future<void> advancePage() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }

    await tester.tap(find.text('点击连接管理'));
    await advancePage();
    await tester.tap(find.text('文件管理'));
    await advancePage();
    expect(tester.takeException(), isNull);
    // 标题横幅（标题、副标题、返回服务器）不再占用文件列表上方的空间。
    expect(find.text('返回服务器'), findsNothing);
    expect(find.textContaining('本地客户端加密连接'), findsNothing);
    // 左侧导航仍是进入文件管理的入口。
    expect(find.text('文件管理'), findsOneWidget);
    expect(find.byTooltip('刷新目录树'), findsOneWidget);
    await tester.tap(find.byTooltip('收起侧边栏'));
    await advancePage();
    expect(find.text('文件管理'), findsNothing);
    expect(find.byTooltip('文件管理'), findsOneWidget);
    expect(find.byTooltip('刷新目录树'), findsOneWidget);
    await tester.tap(find.byTooltip('容器与镜像'));
    await advancePage();
    expect(find.byType(DockerPanel), findsOneWidget);
    await tester.tap(find.byTooltip('展开侧边栏'));
    await advancePage();
    expect(find.text('文件管理'), findsOneWidget);
    expect(find.byType(DockerPanel), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Only the overview page keeps the page banner', (tester) async {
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
      MaterialApp(home: DesktopHome(createApi: (_, _) => NavigationApi())),
    );
    await tester.pumpAndSettle();
    Future<void> advancePage() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }

    await tester.tap(find.text('点击连接管理'));
    await advancePage();
    await tester.tap(find.text('Monitor'));
    await advancePage();
    // Monitor（概览）页保留横幅。
    expect(find.text('Monitor'), findsWidgets);
    expect(find.text('返回服务器'), findsOneWidget);
    expect(find.textContaining('本地客户端加密连接'), findsOneWidget);

    for (final section in ['Nginx 配置', '文件管理', 'Terminal', '容器与镜像']) {
      await tester.tap(find.text(section));
      await advancePage();
      expect(tester.takeException(), isNull, reason: section);
      expect(find.text('返回服务器'), findsNothing, reason: section);
      expect(find.textContaining('本地客户端加密连接'), findsNothing, reason: section);
    }
    await tester.pumpWidget(const SizedBox());
  });
}
