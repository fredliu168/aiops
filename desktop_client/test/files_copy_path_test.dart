import 'dart:io';

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_rename_test.dart' show RenameApi, openFiles;

class _PathApi extends RenameApi {
  _PathApi({this.home = '/home/测试/', this.workspace = '项目 A'});
  final String home;
  final String? workspace;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] != 'home') return super.call(op, prefix: prefix);
    calls.add(op);
    return {
      'home_label': home,
      'workspace': workspace,
      'entries': <Map<String, dynamic>>[
        if (op['path'] == '.') {'kind': 'dir', 'name': '项目 A'},
        {'kind': 'file', 'name': '会议 记录#1.txt', 'bytes': 12},
      ],
    };
  }
}

void main() {
  late List<String> writes;
  setUp(() {
    writes = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        writes.add(call.arguments['text']);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
  });

  Future<void> rightClick(WidgetTester tester, Finder target) async {
    await tester.tap(target, buttons: kSecondaryButton);
    await tester.pumpAndSettle();
  }

  Future<void> copy(WidgetTester tester, {bool directory = false}) async {
    await tester.tap(find.text(directory ? '复制文件夹路径' : '复制文件路径'));
    await tester.pumpAndSettle();
  }

  for (final grid in [false, true]) {
    testWidgets('${grid ? "图标" : "列表"}右键复制工作区内的完整路径，不下载也不改变目录', (tester) async {
      final api = _PathApi();
      await openFiles(tester, api);
      await tester.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, '项目 A'),
          matching: find.byTooltip('打开'),
        ),
      );
      await tester.pumpAndSettle();
      if (grid) {
        await tester.tap(find.byTooltip('图标视图'));
        await tester.pumpAndSettle();
      }
      api.calls.clear();
      await rightClick(tester, find.text('会议 记录#1.txt'));
      expect(find.text('复制到本机'), findsOneWidget);
      await copy(tester);
      expect(writes, ['/home/测试/项目 A/会议 记录#1.txt']);
      expect(find.text('路径已复制'), findsOneWidget);
      expect(api.calls.where((op) => op['op'] != 'serverstatus'), isEmpty);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('只读根目录可以从右键和更多菜单复制路径且不会出现双斜线', (tester) async {
    await openFiles(tester, _PathApi(home: '/', workspace: null));
    final folder = find.widgetWithText(ListTile, '项目 A');
    await rightClick(tester, folder);
    expect(find.text('删除'), findsNothing);
    expect(find.text('重命名'), findsNothing);
    await copy(tester, directory: true);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, '会议 记录#1.txt'),
        matching: find.byTooltip('更多操作'),
      ),
    );
    await tester.pumpAndSettle();
    await copy(tester);
    expect(writes, ['/项目 A', '/会议 记录#1.txt']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('搜索结果使用命中目录，复制后保留搜索窗口', (tester) async {
    await openFiles(tester, _PathApi());
    await tester.enterText(
      find.widgetWithText(TextField, '搜索路径，默认当前目录'),
      '/项目 A',
    );
    await tester.enterText(
      find.widgetWithText(TextField, '文件名，支持 * 和 ?'),
      '*.txt',
    );
    await tester.tap(find.byTooltip('查找文件'));
    await tester.pumpAndSettle();
    final result = find.text('/项目 A/会议 记录#1.txt');
    await rightClick(tester, result);
    await copy(tester);
    expect(writes, ['/home/测试/项目 A/会议 记录#1.txt']);
    expect(result, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('本地文件右键复制原生路径，不触发上传', (tester) async {
    final dir = Directory.systemTemp.createTempSync('copy-path-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}${Platform.pathSeparator}项目 A.txt')
      ..createSync();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: dir.path,
            remoteCount: 0,
            onDirectoryChanged: (_) => fail('不应切换目录'),
            onUpload: (_) async => fail('不应上传'),
            onDownloadHere: (_) async => fail('不应下载'),
          ),
        ),
      ),
    );
    final name = find.text('项目 A.txt');
    for (var n = 0; n < 30 && name.evaluate().isEmpty; n++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    await rightClick(tester, name);
    await copy(tester);
    expect(writes, [file.absolute.path]);
    await tester.pumpWidget(const SizedBox());
  });
}
