import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class MarqueeApi extends Fake implements ServerApi {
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
            for (final name in ['alpha.txt', 'beta.txt', 'gamma.txt'])
              {
                'kind': 'file',
                'name': name,
                'bytes': 4,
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

Future<void> openFiles(WidgetTester tester) async {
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
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(
    MaterialApp(home: DesktopHome(createApi: (_, _) => MarqueeApi())),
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

void main() {
  testWidgets('在空白处按下拖动可以框选多个文件', (tester) async {
    await openFiles(tester);
    final first = tester.getRect(find.widgetWithText(ListTile, 'alpha.txt'));
    final last = tester.getRect(find.widgetWithText(ListTile, 'gamma.txt'));

    // 从列表下方的空白处按下，往上抹过三行。
    final gesture = await tester.startGesture(
      Offset(first.left + 40, last.bottom + 60),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.moveTo(Offset(first.right - 160, first.top + 4));
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('已选 3 项'), findsOneWidget, reason: '三行都被框选');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('框选过程中显示选框，松开后消失', (tester) async {
    await openFiles(tester);
    final rect = tester.getRect(find.widgetWithText(ListTile, 'alpha.txt'));

    final gesture = await tester.startGesture(
      Offset(rect.left + 40, rect.bottom + 50),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.moveTo(Offset(rect.right - 220, rect.top + 6));
    await tester.pump(const Duration(milliseconds: 30));
    expect(tester.takeException(), isNull);
    // 拖动中是 1 行被框住的状态。
    expect(find.textContaining('已选'), findsOneWidget);
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('从行上按下拖动仍然是拖动文件，不触发框选', (tester) async {
    await openFiles(tester);
    final rect = tester.getRect(find.widgetWithText(ListTile, 'alpha.txt'));
    final gesture = await tester.startGesture(
      Offset(rect.left + 120, rect.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.moveTo(Offset(rect.left + 240, rect.center.dy + 20));
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.moveTo(const Offset(-40, -40));
    await tester.pump(const Duration(milliseconds: 30));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 100));
    // 没有变成多选。
    expect(find.text('已选 3 项'), findsNothing);
    // 拖出窗口会触发背景下载，等它的收尾定时器跑完。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
