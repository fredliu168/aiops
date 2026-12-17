import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

class DockerApi extends Fake implements ServerApi {
  final calls = <Map<String, Object?>>[];
  final containers = [
    for (final state in ['running', 'exited'])
      {'ID': state, 'Names': 'app-$state', 'State': state, 'Status': state},
  ];

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    calls.add(op);
    return switch (op['action']) {
      'containers' => containers,
      'images' => [
        {
          'ID': 'test-image',
          'Repository': 'repo',
          'Tag': 'latest',
          'Size': '1MB',
        },
      ],
      'remove' || 'load' || 'start' || 'save' => true,
      _ => throw StateError('unexpected operation $op'),
    };
  }
}

Future<void> _openPanel(WidgetTester tester, DockerApi api) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: DockerPanel(api: api, notify: (_) {}),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openDialog(WidgetTester tester, Finder button) async {
  await tester.tap(button);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('容器按状态排序后分页，搜索跨页匹配并重置页码', (tester) async {
    final api = DockerApi();
    api.containers.addAll([
      for (var i = 0; i < 49; i++)
        {'ID': 'c-$i', 'Names': 'web-$i', 'State': 'running', 'Status': 'Up'},
    ]);
    await _openPanel(tester, api);
    await tester.tap(find.text('状态 ↕'));
    await tester.pumpAndSettle();
    expect(find.text('app-exited'), findsNothing);
    await tester.tap(find.byTooltip('下一页'));
    await tester.pumpAndSettle();
    expect(find.text('app-exited'), findsOneWidget);

    final search = find.byType(TextField);
    await tester.enterText(search, 'WEB-48');
    await tester.pumpAndSettle();
    expect(find.text('web-48'), findsOneWidget);
    expect(find.text('app-exited'), findsNothing);
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(find.text('app-running'), findsOneWidget);
    await tester.tap(find.text('状态 ↑'));
    await tester.pumpAndSettle();
    expect(find.text('状态 ↓'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('app-exited')).dy,
      lessThan(tester.getTopLeft(find.text('app-running')).dy),
    );
  });

  testWidgets('取消启动不发送请求，确认后仅启动目标容器并刷新', (tester) async {
    final api = DockerApi();
    await _openPanel(tester, api);
    final start = find.byTooltip('启动');
    await _openDialog(tester, start);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.calls.where((c) => c['action'] == 'start'), isEmpty);
    await _openDialog(tester, start);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(
      api.calls.where((c) => c['action'] == 'start').single['id'],
      'exited',
    );
    expect(api.calls.last['action'], 'containers');
  });

  testWidgets('按标签筛选镜像并导出到指定服务器路径', (tester) async {
    final api = DockerApi();
    await _openPanel(tester, api);
    await tester.tap(find.text('镜像'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'stable');
    await tester.pumpAndSettle();
    expect(find.text('repo'), findsNothing);
    await tester.enterText(find.byType(TextField), 'LATEST');
    await tester.pumpAndSettle();
    await _openDialog(tester, find.byTooltip('导出'));
    await tester.enterText(find.byType(TextField).last, ' repo.tar ');
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    final save = api.calls.where((c) => c['action'] == 'save').single;
    expect(save['id'], 'test-image');
    expect(save['path'], 'repo.tar');
    expect(api.calls.last['action'], 'images');
  });

  testWidgets(
    'bulk deletion excludes running containers and image import uses server path',
    (tester) async {
      final api = DockerApi();
      await _openPanel(tester, api);
      await tester.tap(find.byType(Checkbox).first);
      await tester.pumpAndSettle();
      await _openDialog(tester, find.byTooltip('删除所选（1）'));
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(
        api.calls.where((c) => c['action'] == 'remove').single['id'],
        'exited',
      );
      await tester.tap(find.text('镜像'));
      await tester.pumpAndSettle();
      expect(find.text('repo'), findsOneWidget);
      await _openDialog(tester, find.text('从服务器路径导入'));
      await tester.enterText(find.byType(TextField).last, 'archive.tar');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(
        api.calls.where((c) => c['action'] == 'load').single['path'],
        'archive.tar',
      );
    },
  );
}
