import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart'
    show MarkdownBody;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

class FakeApi extends Fake implements ServerApi {
  FakeApi({this.models = const []});
  final List<String> models;
  int historyLength = 1;
  Completer<void>? directoryWait;
  final calls = <Map<String, Object?>>[];
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    calls.add(op);
    if (op['op'] == 'home' && op['path'] == 'logs') await directoryWait?.future;
    if (op['op'] == 'home' && op['path'] == 'logs/nginx') {
      throw StateError('No such file or directory (os error 2)');
    }
    return switch (op['op']) {
      'home' => {'entries': [], 'home_label': '/home/user', 'workspace': ''},
      'playground_config' => {
        'model': models.firstOrNull ?? '',
        'models': models,
      },
      'playground_sessions' => [
        {'id': '1', 'title': '测试会话', 'updated': 1},
      ],
      'playground_session' => {
        'title': '测试会话',
        'messages': [
          for (var i = 0; i < historyLength; i++)
            <String, dynamic>{
              'role': 'assistant',
              'text': '**历史回复**\n\n```bash\npwd\n```',
            },
        ],
      },
      'playground_save_session' => true,
      'shell' => {'stdout': '/home/user', 'stderr': '', 'code': 0},
      _ => throw StateError('unexpected operation: $op'),
    };
  }
}

class FolderDropApi extends FakeApi {
  late final Completer<String> uploaded;
  late final Completer<void> refreshed;
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'home') {
      if (op['path'] == 'work/nested') refreshed.complete();
      return {
        'entries': [
          if (op['path'] == 'work') {'name': 'nested', 'kind': 'dir'},
        ],
        'workspace': 'work',
        'home_label': '/home',
      };
    }
    if (op['op'] == 'mkdir') {
      uploaded.complete(op['path'] as String);
      return true;
    }
    return super.call(op, prefix: prefix);
  }
}

void main() {
  testWidgets('深色模式下缩放窗口，侧栏不挤压对话，也不丢失草稿', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final api = FakeApi(models: ['local-model']);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: PlaygroundPanel(api: api, notify: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看主目录'));
    await tester.pumpAndSettle();
    final input = tester.widget<TextField>(find.byType(TextField));
    expect(input.controller!.text, '查看主目录');
    expect(input.focusNode!.hasFocus, isTrue);
    expect(api.calls.where((op) => op['op'] == 'shell'), isEmpty);

    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('收起目录'), findsOneWidget);
    expect(find.byTooltip('收起历史会话'), findsOneWidget);
    for (final size in [const Size(680, 364), const Size(420, 236)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(find.byTooltip('收起目录'), findsNothing);
      expect(find.byTooltip('收起历史会话'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.tap(find.byTooltip('收起历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('服务器目录'));
    await tester.pumpAndSettle();
    expect(find.text('/home/user'), findsOneWidget);
    await tester.tapAt(const Offset(390, 110));
    await tester.pumpAndSettle();
    expect(find.byTooltip('收起目录'), findsNothing);
    expect(input.controller!.text, '查看主目录');
    expect(find.byTooltip('发送').hitTestable(), findsOneWidget);

    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试会话'));
    await tester.pumpAndSettle();
    final markdown = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    expect(markdown.styleSheet!.p!.color!.computeLuminance(), greaterThan(.7));
    expect(find.byTooltip('收起历史会话'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'drop on a collapsed folder uploads inside its workspace-relative path',
    (tester) async {
      final api = FolderDropApi();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlaygroundPanel(api: api, notify: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final row = find.text('nested');
      final surface = tester.widget<DropTarget>(
        find.ancestor(of: row, matching: find.byType(DropTarget)).first,
      );
      final point = tester.getCenter(row);
      await tester.runAsync(() async {
        api.uploaded = Completer<String>();
        api.refreshed = Completer<void>();
        final dir = await Directory.systemTemp.createTemp('drop-test-');
        try {
          surface.onDragDone!(
            DropDoneDetails(
              files: [DropItemFile(dir.path)],
              localPosition: Offset.zero,
              globalPosition: point,
            ),
          );
          expect(
            await api.uploaded.future.timeout(const Duration(seconds: 5)),
            'nested/${dir.uri.pathSegments.where((p) => p.isNotEmpty).last}',
          );
          await api.refreshed.future.timeout(const Duration(seconds: 5));
        } finally {
          await dir.delete();
        }
      });
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'composer keeps send aligned and long model selectable at both widths',
    (tester) async {
      const model = 'fj/aq-gateway-production-instruct';
      final api = FakeApi(models: [model, 'backup']);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      for (final width in [1240.0, 460.0]) {
        tester.view.physicalSize = Size(width, 700);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlaygroundPanel(api: api, notify: (_) {}),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          (tester.getRect(find.byType(TextField)).right -
                  tester.getRect(find.byTooltip('发送')).right)
              .abs(),
          lessThan(8),
        );
        expect(find.byTooltip(model), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.tap(find.text(model));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(CheckedPopupMenuItem<String>, 'backup'),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('backup'), findsOneWidget);
    },
  );
  testWidgets(
    'Pi shows live progress, folds on output, and keeps the trace accessible',
    (tester) async {
      Future<void> render(
        bool active,
        List<Map<String, String>> entries,
      ) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PiProgress(active: active, entries: entries),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final trace = [
        {'kind': 'thinking', 'text': '正在整理查询结果'},
      ];
      await render(true, trace);
      expect(find.text('正在整理查询结果'), findsOneWidget);
      trace.addAll([
        {'kind': 'tool', 'text': 'run_command'},
        {'kind': 'tool', 'text': '执行诊断\ndf -h'},
        {'kind': 'tool', 'text': '诊断完成\nFilesystem Size Used'},
      ]);
      await render(true, trace);
      expect(find.text('df -h'), findsOneWidget);
      expect(find.text('Filesystem Size Used'), findsOneWidget);
      expect(find.text('run_command'), findsNothing);
      await render(false, trace);
      expect(find.text('df -h'), findsNothing);
      final header = find
          .ancestor(of: find.text('思考与执行过程'), matching: find.byType(InkWell))
          .first;
      expect(tester.getSize(header).width, lessThan(230));
      await tester.tap(find.text('思考与执行过程'));
      await tester.pumpAndSettle();
      expect(find.text('df -h'), findsOneWidget);
    },
  );

  testWidgets('回到底部后隐藏最新消息按钮', (tester) async {
    final api = FakeApi()..historyLength = 12;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlaygroundPanel(api: api, notify: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试会话'));
    await tester.pumpAndSettle();
    final list = tester
        .widgetList<ListView>(find.byType(ListView))
        .singleWhere((w) => w.controller != null);
    final pos = list.controller!.position;
    final jump = find.byTooltip('跳到最新消息');
    expect(jump, findsNothing);
    pos.jumpTo(pos.maxScrollExtent - 80);
    await tester.pumpAndSettle();
    expect(jump, findsOneWidget);
    await tester.tap(jump);
    await tester.pumpAndSettle();
    expect(pos.extentAfter, 0);
    expect(jump, findsNothing);
  });
  testWidgets('open history and navigate a remote directory without a model', (
    tester,
  ) async {
    final api = FakeApi();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PlaygroundPanel(api: api, notify: (_) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('历史会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试会话'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('回复选项'), findsOneWidget);
    expect(api.calls.where((c) => c['op'] == 'shell'), isEmpty);
    await tester.tap(find.text('执行命令'));
    await tester.pumpAndSettle();
    expect(api.calls.where((c) => c['op'] == 'shell').single['command'], 'pwd');
    final executed = api.calls.lastWhere(
      (c) => c['op'] == 'playground_save_session',
    );
    expect(
      (executed['messages'] as List).last['meta']['process'].last['text'],
      contains('/home/user'),
    );
    await tester.tap(find.byTooltip('新对话'));
    await tester.pumpAndSettle();
    api.directoryWait = Completer<void>();
    await tester.enterText(find.byType(TextField), 'cd logs');
    final composer = tester
        .widget<TextField>(find.byType(TextField))
        .controller!;
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(composer.text, isEmpty);
    expect(find.text('cd logs'), findsOneWidget);
    expect(find.byTooltip('跳到最新消息'), findsNothing);
    await tester.enterText(find.byType(TextField), '下一条草稿');
    api.directoryWait!.complete();
    await tester.pumpAndSettle();
    expect(composer.text, '下一条草稿');
    expect(
      api.calls.where((c) => c['op'] == 'home' && c['path'] == 'logs'),
      isNotEmpty,
    );
    final saved = api.calls.lastWhere(
      (c) => c['op'] == 'playground_save_session',
    );
    expect((saved['messages'] as List).last['text'], '目录树已切换到 /logs');
    for (final (command, path) in [
      ('cd nginx 目录', 'etc/nginx'),
      ('cd ~/', ''),
      ('cd nginx 目录', 'nginx'),
      ('cd "项目 目录"', 'nginx/项目 目录'),
    ]) {
      await tester.enterText(find.byType(TextField), command);
      await tester.tap(find.byTooltip('发送'));
      await tester.pumpAndSettle();
      final session = api.calls.lastWhere(
        (c) => c['op'] == 'playground_save_session',
      );
      expect((session['messages'] as List).last['text'], '目录树已切换到 /$path');
    }
    expect(tester.takeException(), isNull);
  });
}
