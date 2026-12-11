import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class DragOutApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async =>
      switch (op['op']) {
        'home' || 'page' => <String, dynamic>{
          'entries': <Map<String, dynamic>>[
            {
              'kind': 'file',
              'name': 'readme.txt',
              'bytes': 5,
              'permissions': 'rw-r--r--',
              'modified': 1764900000,
            },
            {
              'kind': 'file',
              'name': 'notes.md',
              'bytes': 9,
              'permissions': 'rw-r--r--',
              'modified': 1764900000,
            },
            {
              'kind': 'file',
              'name': '预算.xlsx',
              'bytes': 4096,
              'permissions': 'rw-r--r--',
              'modified': 1764900000,
            },
            {
              'kind': 'file',
              'name': '导出.csv',
              'bytes': 2048,
              'permissions': 'rw-r--r--',
              'modified': 1764900000,
            },
          ],
          'workspace': '',
          'home_label': '/data',
        },
        'serverstatus' => <String, dynamic>{},
        _ => <String, dynamic>{},
      };
}

Future<void> openFiles(
  WidgetTester tester,
  ServerApi api, {
  String dragOutDir = '/tmp/xingxun-drag-out',
}) async {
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
    'files.dragOutDir': dragOutDir,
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
  await tester.tap(find.byTooltip('列表视图'));
  await tester.pumpAndSettle();
}

/// 把行拖出窗口：第一次移动启动拖拽，第二次移出边界。
Future<void> dragOut(WidgetTester tester, String name) async {
  final rect = tester.getRect(find.widgetWithText(ListTile, name));
  final gesture = await tester.startGesture(
    Offset(rect.left + 120, rect.center.dy),
  );
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.moveTo(Offset(rect.left + 220, rect.center.dy + 30));
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.moveTo(const Offset(-40, -40));
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.up();
  await tester.pump();
}

void main() {
  final originalHandler = dragOutHandler;
  tearDown(() => dragOutHandler = originalHandler);

  testWidgets('把文件拖出窗口会触发下载到本地目录', (tester) async {
    final downloads = <(List<String>, String)>[];
    dragOutHandler = (items, folder) async {
      downloads.add((items.map((e) => '${e['name']}').toList(), folder));
    };
    await openFiles(tester, DragOutApi(), dragOutDir: '/tmp/xingxun-out');

    await dragOut(tester, 'readme.txt');

    expect(downloads, hasLength(1), reason: '拖出窗口应触发下载');
    expect(downloads.single.$1, ['readme.txt']);
    expect(downloads.single.$2, '/tmp/xingxun-out');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('拖到窗口内不会触发下载', (tester) async {
    final downloads = <(List<String>, String)>[];
    dragOutHandler = (items, folder) async {
      downloads.add((items.map((e) => '${e['name']}').toList(), folder));
    };
    await openFiles(tester, DragOutApi());

    final row = find.widgetWithText(ListTile, 'readme.txt');
    final target = find.widgetWithText(ListTile, 'notes.md');
    final gesture = await tester.startGesture(tester.getCenter(row));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.moveTo(tester.getCenter(target));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(downloads, isEmpty, reason: '窗口内拖动不应下载');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('同名文件自动改名', () async {
    final folder = await Directory.systemTemp.createTemp('names-');
    addTearDown(() => folder.delete(recursive: true));
    expect(await availableName(folder.path, 'a.txt'), 'a.txt');
    await File('${folder.path}/a.txt').writeAsString('x');
    expect(await availableName(folder.path, 'a.txt'), 'a (1).txt');
    await File('${folder.path}/a (1).txt').writeAsString('x');
    expect(await availableName(folder.path, 'a.txt'), 'a (2).txt');
    // 无扩展名的名字也能改名。
    await File('${folder.path}/README').writeAsString('x');
    expect(await availableName(folder.path, 'README'), 'README (1)');
  });

  testWidgets('txt 使用 Notepad 图标，其它文档仍用文档图标', (tester) async {
    await openFiles(tester, DragOutApi());
    Image iconOf(String name) => tester.widget<Image>(
      find
          .descendant(
            of: find.widgetWithText(ListTile, name),
            matching: find.byType(Image),
          )
          .first,
    );
    expect(
      (iconOf('readme.txt').image as AssetImage).assetName,
      'assets/macos-icons/txt.png',
    );
    expect(
      (iconOf('notes.md').image as AssetImage).assetName,
      'assets/macos-icons/text.png',
    );
    // Excel 用 Excel 图标；csv 仍用通用表格图标。
    expect(
      (iconOf('预算.xlsx').image as AssetImage).assetName,
      'assets/macos-icons/excel.png',
    );
    expect(
      (iconOf('导出.csv').image as AssetImage).assetName,
      'assets/macos-icons/sheet.png',
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('txt 图标的资源已打包且是有效的 512 像素 PNG', () async {
    final data = await rootBundle.load('assets/macos-icons/txt.png');
    final bytes = data.buffer.asUint8List();
    expect(bytes.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
    expect(bytes.length, greaterThan(1000));
  });

  test('按顺序挑第一个可写目录，跳过写不了的', () async {
    final base = await Directory.systemTemp.createTemp('pick-');
    addTearDown(() => base.delete(recursive: true));
    final good = Directory('${base.path}/good')..createSync();
    // 用一个普通文件冒充目录，create 会失败。
    final broken = File('${base.path}/broken')..writeAsStringSync('x');
    final missing = '${base.path}/missing/deep';

    final picked = await firstWritableDirectory([
      broken.path,
      good.path,
      missing,
    ]);
    expect(picked, good.path);

    final created = await firstWritableDirectory([missing]);
    expect(created, missing, reason: '不存在的目录应当被创建后可用');
    expect(Directory(missing).existsSync(), isTrue);

    expect(await firstWritableDirectory([broken.path]), isNull);
    expect(await firstWritableDirectory(const []), isNull);
  });

  test('firstWritableDirectory 支持注入探测函数', () async {
    final calls = <String>[];
    final picked = await firstWritableDirectory(
      ['a', 'b', 'c'],
      probe: (path) async {
        calls.add(path);
        return path == 'b';
      },
    );
    expect(picked, 'b');
    expect(calls, ['a', 'b']);
  });
}
