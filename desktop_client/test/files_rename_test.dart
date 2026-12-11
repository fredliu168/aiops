import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class RenameApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  final calls = <Map<String, Object?>>[];

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    calls.add(op);
    return switch (op['op']) {
      'home' || 'page' => <String, dynamic>{
        'entries': <Map<String, dynamic>>[
          {
            'kind': 'dir',
            'name': 'releases',
            'permissions': 'rwxr-xr-x',
            'modified': 1764900000,
          },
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
      'rename' => true,
      'serverstatus' => <String, dynamic>{},
      _ => <String, dynamic>{},
    };
  }
}

Future<void> openFiles(WidgetTester tester, ServerApi api) async {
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
}

/// Finder 行为：先单击选中，再在同一行上单击一次才进入重命名。
/// 两次点击要间隔超过双击判定时间，否则会被当成双击（双击是打开）。
Future<void> clickTwice(WidgetTester tester, String name) async {
  final target = find.text(name).last;
  await tester.tap(target);
  await tester.pump(const Duration(milliseconds: 400));
  await tester.tap(target);
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('单击选中后再单击进入重命名，回车提交并发 rename', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);

    await clickTwice(tester, 'readme.txt');
    final field = find.byKey(const ValueKey('file-rename-input'));
    expect(field, findsOneWidget, reason: '再单击后应出现内联输入框');
    // 只选中主文件名，扩展名保持不动。
    final controller = tester.widget<TextField>(field).controller!;
    expect(controller.text, 'readme.txt');
    expect(controller.selection.baseOffset, 0);
    expect(controller.selection.extentOffset, 'readme'.length);

    await tester.enterText(field, 'notes.txt');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }

    final rename = api.calls.where((c) => c['op'] == 'rename').toList();
    expect(rename, hasLength(1));
    expect(rename.single['path'], 'readme.txt');
    expect(rename.single['name'], 'notes.txt');
    expect(find.byKey(const ValueKey('file-rename-input')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('文件夹同样可以再单击进入重命名', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);

    await clickTwice(tester, 'releases');
    final field = find.byKey(const ValueKey('file-rename-input'));
    expect(field, findsOneWidget);
    expect(
      tester.widget<TextField>(field).controller!.text,
      'releases',
      reason: '没有扩展名时整名选中',
    );

    await tester.enterText(field, 'versions');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    final rename = api.calls.where((c) => c['op'] == 'rename').toList();
    expect(rename.single['path'], 'releases');
    expect(rename.single['name'], 'versions');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Esc 取消重命名，不发请求', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);

    await clickTwice(tester, 'readme.txt');
    expect(find.byKey(const ValueKey('file-rename-input')), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('file-rename-input')),
      'changed.txt',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byKey(const ValueKey('file-rename-input')), findsNothing);
    expect(api.calls.where((c) => c['op'] == 'rename'), isEmpty);
    expect(find.text('readme.txt'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('名字没变就提交，不发请求也不报错', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);

    await clickTwice(tester, 'readme.txt');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.calls.where((c) => c['op'] == 'rename'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('图标视图里再单击同样进入重命名', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);
    await tester.tap(find.byTooltip('图标视图'));
    await tester.pumpAndSettle();

    await clickTwice(tester, 'readme.txt');
    expect(find.byKey(const ValueKey('file-rename-input')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('双击是打开、不是重命名；单击一次只选中', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);

    // 单击一次：只选中，不进入重命名。
    await tester.tap(find.text('readme.txt').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('file-rename-input')), findsNothing);
    expect(find.text('已选 1 项'), findsOneWidget);

    // 快速双击：走「打开」，也不会进重命名输入框。
    final target = find.text('readme.txt').last;
    await tester.tap(target);
    await tester.pump(const Duration(milliseconds: 40));
    await tester.tap(target);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('file-rename-input')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('第一次点击只选中，绝不会直接进入重命名', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);
    // 先选中别的行，再点目标行：仍然是选中，不是改名。
    await tester.tap(find.text('releases').last);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('readme.txt').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('file-rename-input')), findsNothing);
    expect(find.text('已选 1 项'), findsOneWidget);

    // 同一行再点一次才进入重命名。
    await tester.tap(find.text('readme.txt').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('file-rename-input')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('图标视图第一次点击也只选中', (tester) async {
    final api = RenameApi();
    await openFiles(tester, api);
    await tester.tap(find.byTooltip('图标视图'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('readme.txt').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('file-rename-input')), findsNothing);

    await tester.tap(find.text('readme.txt').last);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('file-rename-input')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
