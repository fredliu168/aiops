import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/api.dart';
import 'package:xingxun_mobile/main.dart';

class TestApi extends ServerApi {
  TestApi(this.rows) : super('https://example.com', '0' * 64);
  List<Json> rows;
  int refreshes = 0;
  final mutations = <Json>[];
  final response = Completer<String>();

  @override
  Future<dynamic> call(Map<String, Object?> operation) async {
    expect(operation['op'], 'docker');
    if (operation['action'] == 'containers') {
      refreshes++;
      return rows;
    }
    mutations.add(operation);
    return response.future;
  }
}

void main() {
  Future<void> open(WidgetTester t, [TestApi? api]) async {
    t.view.physicalSize = const Size(360, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    if (api != null) addTearDown(api.close);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Monitor(api: api, initial: null, docker: true, active: true),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> swipe(WidgetTester t, String name, {bool left = true}) async {
    await t.drag(find.text(name), Offset(left ? -160 : 160, 0));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    await t.tap(find.text(label));
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
  }

  testWidgets('左滑展示，右滑收起，取消不执行，停止后可重新启动', (t) async {
    await open(t);
    await swipe(t, 'gateway');
    expect(find.text('停止'), findsOneWidget);
    expect(find.text('删除'), findsNothing);
    await swipe(t, 'gateway', left: false);
    expect(find.text('停止'), findsNothing);
    await swipe(t, 'gateway');
    await tap(t, '停止');
    expect(find.textContaining('「gateway」'), findsOneWidget);
    await tap(t, '取消');
    expect(find.text('Up 3 days'), findsOneWidget);
    await t.tap(find.byTooltip('容器操作').first);
    await t.pumpAndSettle();
    await tap(t, '停止');
    await tap(t, '确认停止');
    await t.pumpAndSettle();
    expect(find.text('已停止（演示）'), findsOneWidget);
    await swipe(t, 'gateway');
    expect(find.text('删除'), findsOneWidget);
    await tap(t, '启动');
    await tap(t, '确认启动');
    await t.pumpAndSettle();
    expect(find.text('已启动（演示）'), findsOneWidget);
  });
  testWidgets('筛选后删除需确认，演示状态刷新后保留', (t) async {
    await open(t);
    await t.enterText(find.byType(TextField), 'alpine');
    await t.pumpAndSettle();
    await swipe(t, 'backup');
    await tap(t, '删除');
    expect(find.textContaining('可写层'), findsOneWidget);
    await tap(t, '取消');
    expect(find.text('backup'), findsOneWidget);
    await swipe(t, 'backup');
    await tap(t, '删除');
    await tap(t, '确认删除');
    await t.pumpAndSettle();
    expect(find.text('没有匹配的容器'), findsOneWidget);
    await t.enterText(find.byType(TextField), '');
    await t.tap(find.byTooltip('刷新'));
    await t.pumpAndSettle();
    expect(find.text('backup'), findsNothing);
    expect(find.text('共 2 个 · 2 个运行中'), findsOneWidget);
    expect(find.text('gateway'), findsOneWidget);
  });
  testWidgets('按完整 ID 调用删除，等待期间不会重复发送，异常后刷新实际状态', (t) async {
    final id = 'ab' * 32;
    final api = TestApi([
      sampleContainers.first,
      {...sampleContainers.last, 'ID': id},
    ]);
    await open(t, api);
    await t.enterText(find.byType(TextField), 'back');
    await t.pumpAndSettle();
    await swipe(t, 'backup');
    await tap(t, '删除');
    await t.pump(const Duration(seconds: 11));
    expect(api.refreshes, 1);
    expect(api.mutations, isEmpty);
    await tap(t, '确认删除');
    await t.pump(const Duration(seconds: 11));
    expect(api.refreshes, 1);
    expect(api.mutations, [
      {'op': 'docker', 'action': 'remove', 'id': id},
    ]);
    api.rows = [
      {
        ...sampleContainers.last,
        'ID': id,
        'State': 'running',
        'Status': 'Up 1 second',
      },
    ];
    api.response.completeError(StateError('container is running'));
    await t.pumpAndSettle();
    expect(api.refreshes, 2);
    expect(find.textContaining('container is running'), findsOneWidget);
    expect(find.text('Up 1 second'), findsOneWidget);
    await swipe(t, 'backup');
    expect(find.text('删除'), findsNothing);
    expect(find.text('停止'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('过渡状态和缺少 ID 不允许操作，dead 只提供删除', (t) async {
    final api = TestApi([
      {...sampleContainers.first, 'State': 'removing'},
      {...sampleContainers[1], 'ID': ''},
      {...sampleContainers.last, 'State': 'dead'},
    ]);
    await open(t, api);
    expect(find.byTooltip('容器操作'), findsOneWidget);
    await swipe(t, 'backup');
    expect(find.text('启动'), findsNothing);
    expect(find.text('删除'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
