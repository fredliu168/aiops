import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot;

class _DelayedApi extends CrossWindowApi {
  Completer<void>? nextRead;
  bool fail = false;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    final reply = await super.call(op, prefix: prefix);
    if (op['op'] == 'home') {
      if (fail) throw StateError('读取失败');
      final gate = nextRead;
      nextRead = null;
      if (gate != null) {
        await gate.future;
        reply['home_label'] = '旧目录';
        reply['workspace'] = 'old';
      }
    }
    return reply;
  }
}

// 直接模拟另一个窗口发出的刷新通知，以便精确控制多个请求的完成顺序。
dynamic _panel(WidgetTester tester) => tester.state(
  find.byWidgetPredicate((w) => w.runtimeType.toString() == '_FilesPanel'),
);

void main() {
  testWidgets('后台刷新晚于导航返回时不改变新目录、选择和工作区', (tester) async {
    final api = _DelayedApi();
    await boot(tester, api);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, 'beta'),
        matching: find.byTooltip('打开'),
      ),
    );
    await tester.pumpAndSettle();

    final state = _panel(tester);
    final gate = api.nextRead = Completer<void>();
    final pending = state.refreshChangedDirectories(<String>{'beta'});
    await tester.pump();
    expect(api.nextRead, isNull);
    expect(find.text('b.txt'), findsOneWidget);
    await tester.tap(find.text('全部文件').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('x.txt'));
    await tester.pumpAndSettle();
    gate.complete();
    await pending;
    await tester.pumpAndSettle();

    expect(state.path, '');
    expect(state.location.text, '/');
    expect(state.workspace, '');
    expect(state.home, '/data');
    expect(state.selected, {'x.txt'});
    expect(state.selectionAnchor, 'x.txt');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('同目录刷新保留有效选择，忽略过期和失败响应', (tester) async {
    final api = _DelayedApi();
    await boot(tester, api);
    final state = _panel(tester);
    await tester.tap(find.text('x.txt'));
    await tester.pumpAndSettle();
    final gate = api.nextRead = Completer<void>();
    final pending = state.refreshChangedDirectories(<String>{''});
    await tester.pump();

    api.moved['beta/new.txt'] = '';
    await state.refreshChangedDirectories(<String>{''});
    gate.complete();
    await pending;
    api.fail = true;
    await state.refreshChangedDirectories(<String>{''});
    await tester.pumpAndSettle();
    expect(find.text('new.txt'), findsOneWidget);
    expect(state.selected, {'x.txt'});
    expect(state.selectionAnchor, 'x.txt');
    expect(state.workspace, '');

    api.fail = false;
    api.moved['x.txt'] = 'beta';
    await state.refreshChangedDirectories(<String>{''});
    await tester.pumpAndSettle();
    expect(find.text('x.txt'), findsNothing);
    expect(state.selected, isEmpty);
    expect(state.selectionAnchor, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('下载完成不刷新远程目录，上传只刷新目标且不跳转', (tester) async {
    final folder = Directory.systemTemp.createTempSync('refresh-upload-');
    addTearDown(() => folder.deleteSync());
    final api = CrossWindowApi();
    await boot(tester, api);
    final state = _panel(tester);
    state.openDirectory('beta');
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();

    api.calls.clear();
    await state.startTransfer('下载', 'b.txt', () async {});
    await tester.pump(const Duration(seconds: 5));
    expect(api.calls.where((op) => op['op'] == 'home'), isEmpty);

    await tester.runAsync(() async {
      await state.uploadPaths([folder.path], destination: '');
    });
    await tester.pumpAndSettle();
    expect(
      api.calls.where((op) => op['op'] == 'home').map((op) => op['path']),
      ['.'],
    );
    expect(state.path, 'beta');
    expect(state.selected, {'b.txt'});
    await tester.pumpWidget(const SizedBox());
  });
}
