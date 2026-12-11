import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

const _running =
    '@@XINGXUN-EXTRACT@@ {"phase":"running","files":3,"bytes":1024}\n';
const _done =
    '@@XINGXUN-EXTRACT-DONE@@ {"status":"ok","files":3,"bytes":4096,"skipped":1,"dirs":2,"target":"/data/logs/app"}\n';
const _failed =
    '@@XINGXUN-EXTRACT-DONE@@ {"status":"error","message":"目标文件已存在：a/b.txt"}\n';

class ExtractApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  ExtractApi(this.responses);

  /// 依次返回的轮询输出，用完后重复最后一条。
  final List<String> responses;
  final calls = <Map<String, Object?>>[];
  int polls = 0;

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    calls.add(operation);
    final command = '${operation['command'] ?? ''}';
    if (command.contains('XINGXUN_EXTRACT_SCRIPT_EOF')) {
      return <String, dynamic>{'stdout': 'started\n', 'stderr': ''};
    }
    if (command.startsWith('tail -n 40')) {
      final raw = polls < responses.length
          ? responses[polls]
          : responses.isEmpty
          ? ''
          : responses.last;
      polls++;
      return <String, dynamic>{'stdout': raw};
    }
    return <String, dynamic>{'stdout': ''};
  }
}

Future<void> openExtract(
  WidgetTester tester,
  ServerApi api,
  List<String> notes,
  void Function() refreshed,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => extractArchive(
              api: api,
              context: context,
              archivePath: '/data/logs/app.tar.gz',
              notify: notes.add,
              refresh: () async => refreshed(),
            ),
            child: const Text('解压'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('解压'));
  await tester.pumpAndSettle();
}

class FilesExtractApi extends Fake implements ServerApi {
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
            'name': 'app.tar.gz',
            'bytes': 2048,
            'permissions': '-rw-r--r--',
            'modified': '2026-12-01 10:00',
          },
          {
            'kind': 'file',
            'name': 'notes.txt',
            'bytes': 10,
            'permissions': '-rw-r--r--',
            'modified': '2026-12-01 10:00',
          },
        ],
        // 工作区相对 home 为空，表示 home 本身就是可写根目录。
        'workspace': '',
        'home_label': '/data',
      },
      'shell' => <String, dynamic>{'stdout': 'started\n', 'stderr': ''},
      _ => throw StateError('Unexpected operation $operation'),
    };
  }
}

Future<void> openFilesPanel(WidgetTester tester, ServerApi api) async {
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
  for (var i = 0; i < 3; i++) {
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

void main() {
  testWidgets('选择目标目录后后台解压并轮询到完成', (tester) async {
    final api = ExtractApi([_running, _done]);
    final notes = <String>[];
    var refreshed = 0;
    await openExtract(tester, api, notes, () => refreshed++);

    expect(find.text('解压到指定目录'), findsOneWidget);
    expect(find.text('/data/logs/app.tar.gz'), findsOneWidget);
    // 默认目标目录：去掉压缩后缀的同名目录。
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, '/data/logs/app');

    await tester.tap(find.text('开始解压'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.text('正在解压 app.tar.gz'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(notes.last, contains('已解压到 /data/logs/app'));
    expect(notes.last, contains('跳过 1 个链接或特殊文件'));
    expect(refreshed, 1);
    expect(api.polls, greaterThanOrEqualTo(2));
    expect(
      api.calls.any(
        (call) => '${call['command']}'.contains('XINGXUN_EXTRACT_SCRIPT_EOF'),
      ),
      isTrue,
    );
  });

  testWidgets('目标目录必须是绝对路径', (tester) async {
    final api = ExtractApi([_done]);
    final notes = <String>[];
    await openExtract(tester, api, notes, () {});

    await tester.enterText(find.byType(TextField), 'relative/dir');
    await tester.tap(find.text('开始解压'));
    await tester.pump();
    expect(find.text('请填写绝对路径，例如 /data/backup'), findsOneWidget);
    expect(
      api.calls.any(
        (call) => '${call['command']}'.contains('XINGXUN_EXTRACT_SCRIPT_EOF'),
      ),
      isFalse,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('解压失败时给出服务端原因', (tester) async {
    final api = ExtractApi([_failed]);
    final notes = <String>[];
    await openExtract(tester, api, notes, () {});

    await tester.tap(find.text('开始解压'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(notes.last, contains('解压失败'));
    expect(notes.last, contains('a/b.txt'));
  });

  testWidgets('未完成时可以先关掉窗口让任务在后台继续', (tester) async {
    final api = ExtractApi([_running]);
    final notes = <String>[];
    await openExtract(tester, api, notes, () {});

    await tester.tap(find.text('开始解压'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('后台运行并关闭'), findsOneWidget);
    await tester.tap(find.text('后台运行并关闭'));
    await tester.pumpAndSettle();

    expect(notes.last, contains('后台继续'));
  });

  testWidgets('文件管理里压缩包可以点击解压到指定目录', (tester) async {
    await openFilesPanel(tester, FilesExtractApi());
    expect(find.text('app.tar.gz'), findsOneWidget);

    // 忙状态有转圈动画，这里用显式 pump 而不是 pumpAndSettle。
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    // 行菜单里有「解压到…」。
    await tester.tap(
      find.descendant(
        of: find.ancestor(
          of: find.text('app.tar.gz'),
          matching: find.byType(ListTile),
        ),
        matching: find.byType(MacMenuButton<String>),
      ),
    );
    await settle();
    expect(find.text('解压到…'), findsOneWidget);
    await tester.tap(find.text('解压到…'));
    await settle();
    expect(find.text('解压到指定目录'), findsOneWidget);
    expect(find.text('/data/app.tar.gz'), findsOneWidget);
    await tester.tap(
      find.descendant(of: find.byType(MacDialog), matching: find.text('取消')),
    );
    await settle();

    // 选中后按回车也算「打开」，归档会进解压对话框（双击现在是重命名）。
    await tester.tap(find.text('app.tar.gz'));
    await settle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle();
    expect(find.text('解压到指定目录'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(
            find.descendant(
              of: find.byType(MacDialog),
              matching: find.byType(TextField),
            ),
          )
          .controller
          ?.text,
      '/data/app',
    );
    await tester.tap(
      find.descendant(of: find.byType(MacDialog), matching: find.text('取消')),
    );
    await settle();
    await tester.pumpWidget(const SizedBox());
  });
}
