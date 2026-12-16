import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_paste_test.dart' as setup;

class _Network extends HttpOverrides {}

class _CopyApi extends ServerApi {
  int transfers = 0;
  _CopyApi(int port)
    : super(
        ServerProfile(
          id: 'test',
          name: 'test',
          origin: 'http://127.0.0.1:$port',
        ),
        '00' * 32,
      );
  @override
  void close() {}
  void shutdown() => super.close();
  @override
  Future<bool> checkHealth() async => true;
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'transfer') transfers++;
    return switch (op['op']) {
      'home' => {
        'entries': [
          {'kind': 'file', 'name': 'readme.txt', 'bytes': 5},
        ],
        'workspace': '',
        'home_label': '/data',
      },
      'transfer' => {'token': 'copy-test'},
      'serverstatus' => <String, dynamic>{},
      'save' => true,
      _ => throw StateError('unexpected $op'),
    };
  }
}

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.windows,
    TargetPlatform.macOS,
  });
  testWidgets('Ctrl+C 或 Command+C 下载选中文件后写入本地文件剪贴板', (tester) async {
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    final modifier = windows
        ? LogicalKeyboardKey.controlLeft
        : LogicalKeyboardKey.metaLeft;
    late HttpServer server;
    late Directory cache;
    late _CopyApi api;
    late Completer<List<String>> published;
    await tester.runAsync(() async {
      published = Completer<List<String>>();
      cache = await Directory.systemTemp.createTemp('copy-test-');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.set('x-total', '5');
        request.response.headers.set('x-version', 'version1');
        if (request.headers.value('x-probe') != '1') {
          request.response.write('hello');
        }
        await request.response.close();
      });
      api = HttpOverrides.runWithHttpOverrides(
        () => _CopyApi(server.port),
        _Network(),
      );
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => cache.path,
    );
    messenger.setMockMethodCallHandler(const MethodChannel('pasteboard'), (
      call,
    ) async {
      if (call.method == 'writeFiles') {
        published.complete((call.arguments as List).cast<String>());
      }
      return null;
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('pasteboard'),
        null,
      );
      api.shutdown();
      await server.close(force: true);
      await cache.delete(recursive: true);
    });
    await setup.openFiles(tester, api);
    await tester.tap(find.text('readme.txt'));
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      final paths = await published.future.timeout(const Duration(seconds: 5));
      expect(paths.single, endsWith('${Platform.pathSeparator}readme.txt'));
      expect(await File(paths.single).readAsString(), 'hello');
    });
    await tester.pumpAndSettle();
    expect(find.textContaining(windows ? '文件资源管理器' : 'Finder'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
