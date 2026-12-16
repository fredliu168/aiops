import 'dart:convert';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

/// 桌面模式：两个文件管理窗口，把窗口 A 里的文件拖到窗口 B 的目录行上。
class CrossWindowApi extends Fake implements ServerApi {
  final calls = <Map<String, Object?>>[];

  static final listings = <String, List<Map<String, dynamic>>>{
    '.': [
      {
        'kind': 'dir',
        'name': 'alpha',
        'permissions': 'rwxr-xr-x',
        'modified': 1764900000,
      },
      {
        'kind': 'dir',
        'name': 'beta',
        'permissions': 'rwxr-xr-x',
        'modified': 1764900000,
      },
      {
        'kind': 'file',
        'name': 'x.txt',
        'bytes': 2048,
        'permissions': 'rw-r--r--',
        'modified': 1764900000,
      },
    ],
    'beta': [
      {
        'kind': 'dir',
        'name': 'inner',
        'permissions': 'rwxr-xr-x',
        'modified': 1764900000,
      },
      {
        'kind': 'file',
        'name': 'b.txt',
        'bytes': 1024,
        'permissions': 'rw-r--r--',
        'modified': 1764900000,
      },
    ],
    'beta/inner': [
      {
        'kind': 'file',
        'name': 'c.txt',
        'bytes': 512,
        'permissions': 'rw-r--r--',
        'modified': 1764900000,
      },
    ],
  };

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  /// 已被移动的条目：源目录不再列出，目标目录列出。
  final moved = <String, String>{};

  List<Map<String, dynamic>> _listOf(String request) {
    final rows = [...?listings[request]]
        .map(Map<String, dynamic>.from)
        .toList();
    // 客户端请求根目录时用 '.'，而拖动路径里根目录是 ''。
    final dir = request == '.' ? '' : request;
    final removed = <String>{};
    for (final entry in moved.entries) {
      final parts = entry.key.split('/');
      final name = parts.removeLast();
      final parent = parts.join('/');
      if (parent == dir) removed.add(name);
      if (entry.value == dir && !rows.any((r) => r['name'] == name)) {
        rows.add({
          'kind': 'file',
          'name': name,
          'bytes': 2048,
          'permissions': 'rw-r--r--',
          'modified': 1764900000,
        });
      }
    }
    rows.removeWhere((row) => removed.contains(row['name']));
    return rows;
  }

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    calls.add(operation);
    if (operation['op'] == 'move') {
      final path = '${operation['path']}';
      final target = '${operation['target']}';
      moved[path] = target == '.' ? '' : target;
      return true;
    }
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
      'shell' => <String, dynamic>{'stdout': ''},
      'home' || 'page' => <String, dynamic>{
        'entries': _listOf('${operation['path']}'),
        'workspace': '',
        'home_label': '/data',
      },
      _ => <String, dynamic>{},
    };
  }
}

Finder windowsByKey() => find.byWidgetPredicate(
  (widget) =>
      widget.key is ValueKey<String> &&
      (widget.key! as ValueKey<String>).value.startsWith('desktop-window-'),
);

Finder filesWindows() => find.ancestor(
  of: find.byKey(const ValueKey('file-blank-surface')),
  matching: windowsByKey(),
);

int windowId(WidgetTester tester, int index) {
  final widget = tester.widget<Widget>(filesWindows().at(index));
  final value = (widget.key! as ValueKey<String>).value;
  return int.parse(value.substring('desktop-window-'.length));
}

Finder inWindow(int id, Finder matching) => find.descendant(
  of: find.byKey(ValueKey('desktop-window-$id')),
  matching: matching,
);

/// 打开一行：先单击选中，再按回车（双击才是打开，单击只选中）。
Future<void> openRow(WidgetTester tester, Finder row) async {
  await tester.tap(row);
  await tester.pump(const Duration(milliseconds: 50));
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
}

/// 供调试用例复用：启动并打开文件管理窗口。
Future<void> boot(WidgetTester tester, [ServerApi? api]) async {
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
    'ui.desktop': true,
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(
    XingxunDesktopApp(createApi: (_, _) => api ?? CrossWindowApi()),
  );
  await tester.pumpAndSettle();
  await openServersFromDesktop(tester);
  await tester.tap(find.byTooltip('点击连接管理'));
  await settle(tester);
  await tester.tap(find.byTooltip('文件管理'));
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('列表视图'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('跨窗口把文件拖到另一个窗口的目录行会移动', (tester) async {
    final api = CrossWindowApi();
    await boot(tester, api);

    // 第一个文件管理窗口里再点「新建窗口」，得到第二个窗口。
    final firstId = windowId(tester, 0);
    await tester.tap(inWindow(firstId, find.byTooltip('新建窗口')));
    await tester.pumpAndSettle();
    expect(filesWindows(), findsNWidgets(2));
    final ids = [windowId(tester, 0), windowId(tester, 1)];
    final first = ids[0] < ids[1] ? ids[0] : ids[1];
    final second = ids[0] < ids[1] ? ids[1] : ids[0];

    // 新窗口默认用列表，目录行可直接接收拖放。
    expect(
      inWindow(second, find.widgetWithText(ListTile, 'beta')),
      findsOneWidget,
    );

    // 第二个窗口进入 beta 目录：看到 inner 目录行。
    await openRow(
      tester,
      inWindow(second, find.widgetWithText(ListTile, 'beta')),
    );
    await settle(tester);
    expect(
      inWindow(second, find.widgetWithText(ListTile, 'inner')),
      findsOneWidget,
    );

    // 把第二个窗口拖到右侧，让第一个窗口的文件行露出来。
    await tester.dragFrom(
      tester.getCenter(
        find.descendant(
          of: find.byKey(ValueKey('desktop-window-$second')),
          matching: find.byKey(ValueKey('window-title-$second')),
        ),
      ),
      const Offset(400, 0),
    );
    await settle(tester);

    // 从第一个窗口把 x.txt 拖到第二个窗口的 inner 目录行。
    // 源行整体被拖开的第二个窗口盖住一部分，这里取行内左侧仍然可见的位置。
    final sourceRow = tester.getRect(
      inWindow(first, find.widgetWithText(ListTile, 'x.txt')),
    );
    final gesture = await tester.startGesture(
      Offset(sourceRow.left + 80, sourceRow.center.dy),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.moveTo(
      tester.getCenter(
        inWindow(second, find.widgetWithText(ListTile, 'inner')),
      ),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await settle(tester);

    final moves = api.calls.where((call) => call['op'] == 'move').toList();
    expect(moves, isNotEmpty, reason: '跨窗口拖动应触发 move');
    expect(moves.last['path'], 'x.txt');
    expect(moves.last['target'], 'beta/inner');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('跨窗口拖到列表空白处会移动到该窗口当前目录', (tester) async {
    final api = CrossWindowApi();
    await boot(tester, api);

    // 第二个文件管理窗口：切列表视图并进入 beta。
    final firstId = windowId(tester, 0);
    await tester.tap(inWindow(firstId, find.byTooltip('新建窗口')));
    await tester.pumpAndSettle();
    final ids = [windowId(tester, 0), windowId(tester, 1)];
    final first = ids[0] < ids[1] ? ids[0] : ids[1];
    final second = ids[0] < ids[1] ? ids[1] : ids[0];
    await tester.tap(inWindow(second, find.byTooltip('列表视图')));
    await tester.pumpAndSettle();
    await openRow(
      tester,
      inWindow(second, find.widgetWithText(ListTile, 'beta')),
    );
    await settle(tester);

    // 把第二个窗口拖开，露出第一个窗口的文件行。
    await tester.dragFrom(
      tester.getCenter(
        find.descendant(
          of: find.byKey(ValueKey('desktop-window-$second')),
          matching: find.byKey(ValueKey('window-title-$second')),
        ),
      ),
      const Offset(400, 0),
    );
    await settle(tester);

    // 目标：第二个窗口列表的空白处（最后一行下方）。
    final surface = tester.getRect(
      find.descendant(
        of: find.byKey(ValueKey('desktop-window-$second')),
        matching: find.byKey(const ValueKey('file-blank-surface')),
      ),
    );
    final target = Offset(surface.center.dx, surface.bottom - 20);
    final sourceRow = tester.getRect(
      inWindow(first, find.widgetWithText(ListTile, 'x.txt')),
    );

    final gesture = await tester.startGesture(
      Offset(sourceRow.left + 80, sourceRow.center.dy),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.moveTo(
      Offset(sourceRow.left + 160, sourceRow.center.dy + 20),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.moveTo(target);
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await settle(tester);

    final moves = api.calls.where((call) => call['op'] == 'move').toList();
    expect(moves, isNotEmpty, reason: '拖到空白处应触发 move');
    expect(moves.last['path'], 'x.txt');
    expect(moves.last['target'], 'beta');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('移动后源窗口会刷新，被移动的行不再残留', (tester) async {
    final api = CrossWindowApi();
    await boot(tester, api);

    final firstId = windowId(tester, 0);
    await tester.tap(inWindow(firstId, find.byTooltip('新建窗口')));
    await tester.pumpAndSettle();
    final ids = [windowId(tester, 0), windowId(tester, 1)];
    final first = ids[0] < ids[1] ? ids[0] : ids[1];
    final second = ids[0] < ids[1] ? ids[1] : ids[0];
    await tester.tap(inWindow(second, find.byTooltip('列表视图')));
    await tester.pumpAndSettle();
    await openRow(
      tester,
      inWindow(second, find.widgetWithText(ListTile, 'beta')),
    );
    await settle(tester);

    await tester.dragFrom(
      tester.getCenter(
        find.descendant(
          of: find.byKey(ValueKey('desktop-window-$second')),
          matching: find.byKey(ValueKey('window-title-$second')),
        ),
      ),
      const Offset(400, 0),
    );
    await settle(tester);

    expect(
      inWindow(first, find.widgetWithText(ListTile, 'x.txt')),
      findsOneWidget,
    );

    final target = tester.getRect(
      find.descendant(
        of: find.byKey(ValueKey('desktop-window-$second')),
        matching: find.byKey(const ValueKey('file-blank-surface')),
      ),
    );
    final sourceRow = tester.getRect(
      inWindow(first, find.widgetWithText(ListTile, 'x.txt')),
    );
    final gesture = await tester.startGesture(
      Offset(sourceRow.left + 80, sourceRow.center.dy),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.moveTo(
      Offset(sourceRow.left + 160, sourceRow.center.dy + 20),
    );
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.moveTo(Offset(target.center.dx, target.bottom - 20));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await settle(tester);

    // 源窗口（第一个）里的 x.txt 必须消失；目标窗口里出现。
    expect(
      inWindow(first, find.widgetWithText(ListTile, 'x.txt')),
      findsNothing,
      reason: '源窗口应刷新，被移动的行不能残留',
    );
    expect(
      inWindow(second, find.widgetWithText(ListTile, 'x.txt')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
