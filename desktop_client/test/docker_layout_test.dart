import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

class DockerApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async =>
      switch (op['action']) {
        'containers' => [
          {
            'ID': 'running',
            'Names': 'running',
            'State': 'running',
            'Status': 'Up',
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

    final card = tester.getRect(find.byType(Card));
    final toolbar = tester.getRect(find.byType(SegmentedButton<bool>));
    // 工具栏贴着卡片内容区左侧，而不是被居中。
    expect(
      toolbar.left - card.left,
      lessThan(24),
      reason: '工具栏应靠左显示，实际左偏移 ${toolbar.left - card.left}',
    );
    expect(toolbar.width, lessThan(card.width * 0.8));

    // 镜像页的本地导入按钮同样靠左。
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();
    final import = tester.getRect(find.text('拖入镜像归档文件'));
    expect(
      import.left - card.left,
      lessThan(96),
      reason: '导入按钮应靠左显示，实际左偏移 ${import.left - card.left}',
    );
    expect(tester.takeException(), isNull);
  });
}
