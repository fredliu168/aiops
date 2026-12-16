import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart'
    show AndroidOptions, LinuxOptions, WebOptions, WindowsOptions;
import 'package:file_picker_platform_interface/file_picker_platform_interface.dart'
    show FilePickerPlatform;
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    hide AndroidOptions, LinuxOptions, WebOptions, WindowsOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

/// 让目录选择器直接返回测试目录。
class _FixedPicker extends FilePickerPlatform {
  _FixedPicker(this.directory);
  final String directory;

  @override
  Future<Uri?> pickDirectory({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => Uri.directory(directory);
}

class BulkApi extends ServerApi {
  BulkApi(int port)
    : super(
        ServerProfile(id: 't', name: 't', origin: 'http://127.0.0.1:$port'),
        '00' * 32,
      );

  @override
  void close() {}

  void shutdown() => super.close();

  @override
  Future<bool> checkHealth() async => true;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    return switch (op['op']) {
      'home' || 'page' => <String, dynamic>{
        'entries': <Map<String, dynamic>>[
          for (final name in ['a.txt', 'b.txt'])
            {
              'kind': 'file',
              'name': name,
              'bytes': 2,
              'permissions': 'rw-r--r--',
              'modified': 1764900000,
            },
        ],
        'workspace': '',
        'home_label': '/data',
      },
      'transfer' => {'token': 'bulk'},
      'serverstatus' => <String, dynamic>{},
      _ => <String, dynamic>{},
    };
  }
}

void main() {
  testWidgets('多选后点「下载所选」会把整批打包下载', (tester) async {
    late HttpServer server;
    late BulkApi api;
    late Directory out;
    await tester.runAsync(() async {
      out = await Directory.systemTemp.createTemp('bulk-dl-');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        const body = 'hi';
        request.response.headers.set('x-total', '${body.length}');
        request.response.headers.set('x-version', 'v1');
        request.response.write(body);
        await request.response.close();
      });
      api = BulkApi(server.port);
    });
    addTearDown(() async {
      api.shutdown();
      await server.close(force: true);
      if (out.existsSync()) out.deleteSync(recursive: true);
    });
    FilePickerPlatform.instance = _FixedPicker(out.path);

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
      MaterialApp(home: DesktopHome(createApi: (_, _) => api)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('点击连接管理'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.tap(find.text('文件管理'));
    for (var i = 0; i < 6; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.tap(find.byTooltip('列表视图'));
    await tester.pumpAndSettle();

    // 勾选两个文件。
    for (final name in ['a.txt', 'b.txt']) {
      await tester.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, name),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
    }
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(find.byTooltip('下载所选'));
    for (var i = 0; i < 6; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 1)),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    }

    final texts = find
        .descendant(
          of: find.byKey(const ValueKey('file-transfers')),
          matching: find.byType(Text),
        )
        .evaluate()
        .map((e) => (e.widget as Text).data)
        .toList();
    expect(
      find.byKey(const ValueKey('file-transfers')),
      findsOneWidget,
      reason: '应该有后台传输任务',
    );
    // 多选下载会打包成一个任务，而不是静默什么都不做。
    expect(texts, contains('2 个条目'));
    expect(texts.any((t) => t == '失败'), isFalse, reason: '不应该在目录选择这一步就失败');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
