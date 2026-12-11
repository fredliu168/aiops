import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

/// 传输操作由测试放行，用来观察「传输中」的界面状态。
class GatedApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  final gate = Completer<void>();

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    return switch (op['op']) {
      'home' || 'page' => <String, dynamic>{
        'entries': <Map<String, dynamic>>[
          {
            'kind': 'file',
            'name': 'readme.txt',
            'bytes': 5,
            'permissions': 'rw-r--r--',
            'modified': 1764900000,
          },
        ],
        'workspace': '',
        'home_label': '/data',
      },
      'transfer' => () async {
        await gate.future.timeout(const Duration(seconds: 5));
        return {'token': 'gated'};
      }(),
      'serverstatus' => <String, dynamic>{},
      _ => <String, dynamic>{},
    };
  }
}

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
  testWidgets('下载在后台进行，界面不被锁住，可以取消', (tester) async {
    final api = GatedApi();
    final out = Directory.systemTemp.createTempSync('bg-transfer-');
    addTearDown(() => out.deleteSync(recursive: true));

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
      'files.dragOutDir': out.path,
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

    // 拖出窗口触发下载：请求卡在 gate 上，任务停在 0%。
    await dragOut(tester, 'readme.txt');
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    final strip = find.byKey(const ValueKey('file-transfers'));
    expect(strip, findsOneWidget, reason: '传输进度显示在后台传输条里');
    expect(
      find.descendant(of: strip, matching: find.textContaining('0%')),
      findsOneWidget,
    );
    // 没有进入前台 busy 状态：不会出现「正在处理 / 取消」那一整行按钮，
    // 列表里的复选框依然可点。
    final row = find.widgetWithText(ListTile, 'readme.txt');
    expect(
      tester
          .widget<Checkbox>(
            find.descendant(of: row, matching: find.byType(Checkbox)),
          )
          .onChanged,
      isNotNull,
      reason: '传输中列表仍可交互',
    );
    // 传输期间还能切到别的目录/刷新。
    await tester.tap(find.byTooltip('刷新'));
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(ListTile), findsWidgets, reason: '刷新后列表仍在');

    // 取消：任务停下并标记失败，条上出现移除按钮。
    await tester.tap(find.descendant(of: strip, matching: find.text('取消')));
    await tester.runAsync(() async {
      api.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    for (var i = 0; i < 4; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(
      find.descendant(of: strip, matching: find.text('已取消')),
      findsOneWidget,
      reason: '取消后任务立刻标记为已取消',
    );
    // 移除任务后传输条消失。
    await tester.tap(find.byTooltip('移除'));
    await tester.pump();
    expect(find.byKey(const ValueKey('file-transfers')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
