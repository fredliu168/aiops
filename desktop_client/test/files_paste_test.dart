import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class PasteApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  final calls = <Map<String, Object?>>[];

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    calls.add(operation);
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
      'home' || 'page' => <String, dynamic>{
        'entries': [
          {
            'kind': 'file',
            'name': 'readme.txt',
            'bytes': 10,
            'permissions': '-rw-r--r--',
            'modified': '2026-12-01 10:00',
          },
        ],
        // 工作区相对 home 为空，表示 home 本身就是可写根目录。
        'workspace': '',
        'home_label': '/data',
      },
      'mkdir' => true,
      'shell' => <String, dynamic>{'stdout': ''},
      _ => throw StateError('Unexpected operation $operation'),
    };
  }
}

Future<void> openFiles(WidgetTester tester, ServerApi api) async {
  tester.view.physicalSize = const Size(1440, 1000);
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
  await tester.tap(find.text('点击连接管理'));
  for (var i = 0; i < 4; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
  await tester.tap(find.text('文件管理'));
  for (var i = 0; i < 6; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
}

Future<void> pressPaste(WidgetTester tester, {bool shift = false}) async {
  // 上传要读本地文件，真实 I/O 必须在 runAsync 的真实事件循环里发起。
  await tester.runAsync(() async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await Future<void>.delayed(const Duration(milliseconds: 800));
  });
  for (var i = 0; i < 3; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  setUp(() {
    // 默认还原真实剪贴板读取，避免测试之间互相影响。
    readClipboardPaths = Pasteboard.files;
  });

  testWidgets('⌘V 把剪贴板里的文件夹上传到当前目录', (tester) async {
    final clipboard = Directory.systemTemp.createTempSync('xingxun-paste-');
    addTearDown(() => clipboard.deleteSync(recursive: true));
    readClipboardPaths = () async => [clipboard.path];

    final api = PasteApi();
    await openFiles(tester, api);
    expect(find.text('readme.txt'), findsOneWidget);

    await pressPaste(tester);

    final created = api.calls
        .where((call) => call['op'] == 'mkdir')
        .map((call) => '${call['path']}')
        .toList();
    expect(created, hasLength(1));
    expect(created.single, clipboard.path.split(Platform.pathSeparator).last);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('剪贴板里没有文件时给出提示', (tester) async {
    readClipboardPaths = () async => [];
    await openFiles(tester, PasteApi());
    await pressPaste(tester);
    expect(find.text('剪贴板里没有可上传的文件'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('剪贴板里的路径不存在时给出提示', (tester) async {
    readClipboardPaths = () async => ['/definitely/not/here.tar.gz'];
    await openFiles(tester, PasteApi());
    await pressPaste(tester);
    expect(find.text('剪贴板里的文件不存在或无法读取'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('带 Shift 的粘贴组合键不触发上传', (tester) async {
    final clipboard = Directory.systemTemp.createTempSync('xingxun-paste-');
    addTearDown(() => clipboard.deleteSync(recursive: true));
    readClipboardPaths = () async => [clipboard.path];
    final api = PasteApi();
    await openFiles(tester, api);
    await pressPaste(tester, shift: true);
    expect(api.calls.where((call) => call['op'] == 'mkdir'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('不在文件列表页时粘贴快捷键不触发上传', (tester) async {
    final clipboard = Directory.systemTemp.createTempSync('xingxun-paste-');
    addTearDown(() => clipboard.deleteSync(recursive: true));
    readClipboardPaths = () async => [clipboard.path];
    final api = PasteApi();
    await openFiles(tester, api);

    await tester.tap(find.text('Monitor'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    await pressPaste(tester);
    expect(api.calls.where((call) => call['op'] == 'mkdir'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
