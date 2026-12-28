import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class SortApi extends Fake implements ServerApi {
  static final entries = [
    {
      'kind': 'file',
      'name': 'zeta.log',
      'bytes': 1024,
      'permissions': '-rw-r--r--',
      'modified': 1765000000,
    },
    {
      'kind': 'file',
      'name': 'alpha.txt',
      'bytes': 4096,
      'permissions': '-rw-rw-rw-',
      'modified': 1765100000,
    },
    {
      'kind': 'file',
      'name': 'Middle.md',
      'bytes': 2048,
      'permissions': '-rw-r-x-r-x',
      'modified': 1764900000,
    },
  ];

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
        'entries': entries,
        'workspace': '',
        'home_label': '/data',
      },
      'shell' => <String, dynamic>{'stdout': ''},
      _ => <String, dynamic>{},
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
}

class CompletionApi extends SortApi {
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'home' && op['hide_hidden'] == false) {
      calls.add(op);
      return {
        'entries': [
          {'name': 'docs', 'kind': 'dir'},
          {'name': 'downloads', 'kind': 'dir'},
          {'name': 'demo.txt', 'kind': 'file'},
          {'name': '中文目录', 'kind': 'dir'},
        ],
      };
    }
    return super.call(op, prefix: prefix);
  }
}

void main() {
  testWidgets('路径 Tab 补全单目录并选择多个候选', (tester) async {
    final api = CompletionApi();
    await openFiles(tester, api);
    final field = find.widgetWithText(TextField, '转到目录');
    await tester.enterText(field, '/中');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '/中文目录/');
    await tester.enterText(field, '/d');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.text('demo.txt/'), findsNothing);
    await tester.tap(find.text('downloads/'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '/downloads/');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('无障碍启用时路径栏可连续输入与跳转', (tester) async {
    final semantics = tester.ensureSemantics();

    final api = SortApi();
    await openFiles(tester, api);
    final field = find.widgetWithText(TextField, '转到目录');
    for (final path in ['/logs', '/data/config', '/']) {
      await tester.enterText(field, path);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(field).controller!.text,
        path == '/data/config' ? '/config' : path,
      );
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox());
    semantics.dispose();
  });

  testWidgets('图标视图支持 Command 多选和 Shift 连选并保留到列表视图', (tester) async {
    await openFiles(tester, SortApi());
    await tester.tap(find.byTooltip('图标视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('alpha.txt'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.tap(find.text('zeta.log'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.text('alpha.txt'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.tap(find.text('zeta.log'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(find.text('已选 3 项'), findsOneWidget);
    await tester.tap(find.byTooltip('列表视图'));
    await tester.pumpAndSettle();
    expect(find.text('已选 3 项'), findsOneWidget);
  });

  testWidgets('文件名通配符搜索并打开所在目录', (tester) async {
    final api = SortApi();
    await openFiles(tester, api);
    await tester.enterText(
      find.widgetWithText(TextField, '搜索路径，默认当前目录'),
      '/logs',
    );
    await tester.enterText(
      find.widgetWithText(TextField, '文件名，支持 * 和 ?'),
      '*.l?g',
    );
    await tester.tap(find.byTooltip('查找文件'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('找到 1 个文件'), findsOneWidget);
    await tester.tap(find.text('/logs/zeta.log'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(api.calls.lastWhere((op) => op['op'] == 'home')['path'], 'logs');
    expect(find.widgetWithText(TextButton, 'logs'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('拖动分隔线同步调整列宽，保留选中项和排序', (tester) async {
    await openFiles(tester, SortApi());
    await tester.tap(find.text('alpha.txt'));
    await tester.pumpAndSettle();

    double left(String text) => tester.getTopLeft(find.text(text)).dx;
    Offset divider(String label) => tester
        .getRect(
          find.ancestor(of: find.text(label), matching: find.byType(InkWell)),
        )
        .centerLeft;
    final size = left('大小');
    final kind = left('类型');
    final mouse = await tester.startGesture(
      divider('大小'),
      kind: PointerDeviceKind.mouse,
    );
    // 拉宽名称超过一列的余量，拖回时应恢复其它列的位置。
    await mouse.moveBy(const Offset(110, 0));
    await tester.pump();
    expect(left('大小'), closeTo(size + 110, .01));
    expect(left('类型'), greaterThan(kind));
    expect(left('4.0 KB'), closeTo(left('大小'), .01));
    expect(left('TXT 文档'), closeTo(left('类型'), .01));
    await mouse.moveBy(const Offset(-86, 0));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(left('大小'), closeTo(size + 24, .01));
    expect(left('类型'), closeTo(kind, .01));
    expect(find.text('已选 1 项'), findsOneWidget);
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(top('alpha.txt'), lessThan(top('zeta.log')));

    await tester.tap(find.text('大小'));
    await tester.pumpAndSettle();
    expect(top('zeta.log'), lessThan(top('alpha.txt')));
    expect(left('4.0 KB'), closeTo(size + 24, .01));

    // 即使鼠标只上报一次位移，也能从其他分隔线向左调节。
    final permissions = left('读写权限');
    final drag = await tester.startGesture(
      divider('读写权限'),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(-40, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(left('读写权限'), closeTo(permissions - 40, .01));
    expect(left('-rw-rw-rw-'), closeTo(left('读写权限'), .01));
    expect(left('类型'), closeTo(kind, .01));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('文件列表显示标题栏并支持点击排序', (tester) async {
    await openFiles(tester, SortApi());

    // 宽屏除文件类型外还应保留权限列。
    for (final label in ['名称', '大小', '类型', '读写权限', '修改时间']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // 每行的大小 / 权限 / 修改时间列都在。
    expect(find.text('4.0 KB'), findsOneWidget);
    expect(find.text('-rw-rw-rw-'), findsOneWidget);

    double top(String name) => tester.getTopLeft(find.text(name)).dy;
    double left(String text) => tester.getTopLeft(find.text(text)).dx;

    // 列头与行内单元格严格对齐。
    expect(left('名称'), closeTo(left('alpha.txt'), .01));
    expect(left('大小'), closeTo(left('4.0 KB'), .01));
    expect(left('类型'), closeTo(left('TXT 文档'), .01));
    expect(left('读写权限'), closeTo(left('-rw-rw-rw-'), .01));
    // 列头上的排序箭头（工具栏也有 arrow_upward，所以要限定在「名称」单元格内）。
    Finder headerArrow(IconData icon) => find.descendant(
      of: find.ancestor(of: find.text('名称'), matching: find.byType(InkWell)),
      matching: find.byIcon(icon),
    );

    // 默认按名称升序（忽略大小写）。
    expect(top('alpha.txt'), lessThan(top('Middle.md')));
    expect(top('Middle.md'), lessThan(top('zeta.log')));
    expect(find.text('名称'), findsOneWidget);
    expect(headerArrow(Icons.arrow_upward), findsOneWidget);

    // 点「名称」切换为降序。
    await tester.tap(find.text('名称'));
    await tester.pump();
    expect(top('zeta.log'), lessThan(top('Middle.md')));
    expect(top('Middle.md'), lessThan(top('alpha.txt')));
    expect(headerArrow(Icons.arrow_downward), findsOneWidget);

    // 点「大小」按字节数升序：zeta < Middle < alpha。
    await tester.tap(find.text('大小'));
    await tester.pump();
    expect(top('zeta.log'), lessThan(top('Middle.md')));
    expect(top('Middle.md'), lessThan(top('alpha.txt')));

    // 再点一次「大小」变降序。
    await tester.tap(find.text('大小'));
    await tester.pump();
    expect(top('alpha.txt'), lessThan(top('Middle.md')));
    expect(top('Middle.md'), lessThan(top('zeta.log')));

    // 类型按显示的文件格式排序，名称顺序不影响结果。
    await tester.tap(find.text('类型'));
    await tester.pump();
    expect(top('zeta.log'), lessThan(top('Middle.md')));
    expect(top('Middle.md'), lessThan(top('alpha.txt')));

    // 点「修改时间」按 mtime 升序：Middle < zeta < alpha。
    await tester.tap(find.text('修改时间'));
    await tester.pump();
    expect(top('Middle.md'), lessThan(top('zeta.log')));
    expect(top('zeta.log'), lessThan(top('alpha.txt')));

    // 点「权限」按权限串排序：-rw-r--r-- < -rw-r-x-r-x < -rw-rw-rw-。
    await tester.tap(find.text('读写权限'));
    await tester.pump();
    expect(top('zeta.log'), lessThan(top('Middle.md')));
    expect(top('Middle.md'), lessThan(top('alpha.txt')));

    await tester.pumpWidget(const SizedBox());
  });
}
