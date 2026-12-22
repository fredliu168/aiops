import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoSlidingSegmentedControl;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_window_test.dart' show WindowApi, windowsByKey;
import 'support/desktop.dart';

class DockerApi extends WindowApi {
  DockerApi()
    : super(
        const ServerProfile(
          id: 'test',
          name: '测试服务器',
          origin: 'http://localhost',
          rememberSecret: true,
        ),
      );

  static const ports = '127.0.0.1:8080->80/tcp, 127.0.0.1:8443->443/tcp';
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] != 'docker') return super.call(op, prefix: prefix);
    return switch (op['action']) {
      'containers' => [
        {
          'ID': 'running',
          'Names': 'running',
          'State': 'running',
          'Status': 'Up',
          'Image': 'registry.example.com/project/production:stable',
          'Ports': ports,
        },
      ],
      'images' => [
        {
          'ID': 'test-image',
          'Repository': 'repo',
          'Tag': 'latest',
          'Size': '1MB',
        },
      ],
      _ => true,
    };
  }
}

class _LocalNetwork extends HttpOverrides {}

class _ImportApi extends ServerApi {
  _ImportApi(int port)
    : super(
        ServerProfile(
          id: 'test',
          name: 'test',
          origin: 'http://127.0.0.1:$port',
        ),
        '00' * 32,
      );
  final actions = <String>[];
  final complete = Completer<void>();
  String? uploadedPath;
  String? loadedPath;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    final action = (op['action'] ?? op['op']) as String;
    actions.add(action);
    if (action == 'transfer') {
      uploadedPath = (op['file'] as Map)['path'] as String;
      return {'token': 'test-token'};
    }
    if (action == 'load') loadedPath = op['path'] as String;
    if (action == 'images' && actions.contains('load')) complete.complete();
    return action == 'images' || action == 'containers'
        ? <Map<String, dynamic>>[]
        : true;
  }
}

void main() {
  testWidgets('从文件选择按钮外拖入归档会上传、导入并刷新列表', (tester) async {
    late _ImportApi api;
    late HttpServer server;
    late Directory temp;
    final received = <int>[];
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.forEach(received.addAll);
        request.response.write('{"offset":${received.length}}');
        await request.response.close();
      });
      api = HttpOverrides.runWithHttpOverrides(
        () => _ImportApi(server.port),
        _LocalNetwork(),
      );
      temp = await Directory.systemTemp.createTemp('image-drop-');
      await File('${temp.path}/test.tar').writeAsBytes([1, 2, 3]);
    });
    addTearDown(() async {
      api.close();
      await server.close(force: true);
      await temp.delete(recursive: true);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DockerPanel(api: api, notify: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();
    final point = tester.getCenter(find.text('暂无资源'));
    Future<void> native(String method, dynamic args) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'desktop_drop',
        const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)),
        (_) {},
      );
    }

    await native('entered', [point.dx, point.dy]);
    await tester.pump();
    expect(find.text('松开以导入镜像'), findsOneWidget);
    await tester.runAsync(() async {
      await native('performOperation_macos', [
        {'path': '${temp.path}/test.tar', 'isDirectory': false},
      ]);
      await api.complete.future.timeout(const Duration(seconds: 5));
    });
    await tester.pumpAndSettle();
    expect(received, [1, 2, 3]);
    expect(api.loadedPath, api.uploadedPath);
    expect(
      api.actions,
      containsAllInOrder(['mkdir', 'transfer', 'load', 'delete', 'images']),
    );
  });

  testWidgets('容器与镜像面板的工具栏靠左对齐', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DockerPanel(api: DockerApi(), notify: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final panel = tester.getRect(find.byType(DockerPanel));
    final toolbar = tester.getRect(
      find.byType(CupertinoSlidingSegmentedControl<bool>),
    );
    // 工具栏贴着窗口内容区左侧，而不是被居中。
    expect(
      toolbar.left - panel.left,
      lessThan(24),
      reason: '工具栏应靠左显示，实际左偏移 ${toolbar.left - panel.left}',
    );
    expect(toolbar.width, lessThan(panel.width * 0.8));

    // 镜像页的本地导入按钮同样靠左。
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();
    final import = tester.getRect(find.text('拖入镜像归档文件'));
    expect(
      import.left - panel.left,
      lessThan(96),
      reason: '导入按钮应靠左显示，实际左偏移 ${import.left - panel.left}',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('深色窗口缩到 420 × 280 后仍能搜索、查看端口和操作镜像', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = DockerApi();
    SharedPreferences.setMockInitialValues({
      'xingxun.desktop.servers.v1': jsonEncode([api.profile.toJson()]),
      'ui.desktop': true,
      'ui.dark': true,
    });
    FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
    await tester.pumpWidget(XingxunDesktopApp(createApi: (_, _) => api));
    await tester.pumpAndSettle();
    await openServersFromDesktop(tester);
    await tester.tap(find.byTooltip('点击连接管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('容器与镜像'));
    await tester.pumpAndSettle();
    final panel = find.byType(DockerPanel);
    final window = find.ancestor(of: panel, matching: windowsByKey());
    final key = tester.widget(window).key! as ValueKey<String>;
    final id = key.value.substring('desktop-window-'.length);
    final handle = find.byKey(ValueKey('resize-$id-1.0-1.0'));
    await tester.dragFrom(tester.getCenter(handle), const Offset(-720, -490));
    await tester.pumpAndSettle();
    expect(tester.getSize(window), const Size(420, 280));
    expect(tester.getSize(panel), const Size(420, 236));
    expect(find.byTooltip('重启').hitTestable(), findsOneWidget);
    expect(find.byTooltip(DockerApi.ports).hitTestable(), findsOneWidget);
    final field = find.descendant(of: panel, matching: find.byType(TextField));
    await tester.enterText(field, 'missing');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配项'), findsOneWidget);
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('停止').hitTestable(), findsOneWidget);
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('从服务器路径导入').hitTestable(), findsOneWidget);
    expect(find.text('选择文件').hitTestable(), findsOneWidget);
    expect(find.byTooltip('导出').hitTestable(), findsOneWidget);
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byTooltip('删除所选（1）').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
