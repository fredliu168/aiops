import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

/// Flutter 3.50 的 macOS 无障碍桥回归：值会变化的 SelectableText 会触发
/// `-[AXPlatformNodeCocoa startEditing]` 让进程 abort（flutter/flutter#196761）。
/// 这些用例守住「会变的文本不再用 SelectableText」这条约定。
class DockerNoteApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    return switch (operation['op']) {
      'docker' => <dynamic>[
        <String, dynamic>{
          'ID': 'sha256:abc',
          'Repository': 'nginx',
          'Tag': 'latest',
          'Size': '142MB',
          'Names': 'web',
          'State': 'running',
        },
      ],
      _ => throw StateError('Unexpected operation $operation'),
    };
  }
}

void main() {
  testWidgets('容器与镜像面板的操作结果用普通 Text 加复制按钮', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DockerPanel(api: DockerNoteApi(), notify: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();

    // 选择本地归档：测试环境没有插件实现，会以错误信息写入结果区。
    await tester.tap(find.text('选择文件'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    }

    expect(find.byType(SelectableText), findsNothing);
    expect(find.byTooltip('复制'), findsOneWidget);
    expect(find.byType(Text).evaluate(), isNotEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Shell 输出区不再使用 SelectableText', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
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
      MaterialApp(home: DesktopHome(createApi: (_, _) => FakeServerApi())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('点击连接管理'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.tap(find.text('Terminal'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(find.byType(SelectableText), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}

class FakeServerApi extends Fake implements ServerApi {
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
  }) async {
    return switch (operation['op']) {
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
      'shell' => <String, dynamic>{
        'stdout': 'hello\n',
        'stderr': '',
        'code': 0,
        'timed_out': false,
        'cwd': '/',
      },
      'home' || 'page' => <String, dynamic>{
        'entries': <dynamic>[],
        'workspace': '',
        'home_label': '/',
      },
      _ => <String, dynamic>{},
    };
  }
}
