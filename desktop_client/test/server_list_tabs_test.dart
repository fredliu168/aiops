import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_chrome_test.dart' show DesktopApi;
import 'support/desktop.dart';

void main() {
  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  testWidgets('默认与 SSH 标签独立搜索，筛选后编辑正确的 SSH 连接', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const server = ServerProfile(
      id: 'web',
      name: 'Web',
      origin: 'https://web.example',
    );
    SharedPreferences.setMockInitialValues({
      'ui.desktop': true,
      'xingxun.desktop.servers.v1': jsonEncode([server.toJson()]),
      'ssh.profiles.v1': [
        '{"name":"A","host":"one.example","port":"22","user":"alice"}',
        '{"name":"B","host":"two.example","port":"2222","user":"bob"}',
      ],
    });
    await tester.pumpWidget(
      XingxunDesktopApp(createApi: (p, _) => DesktopApi(p)),
    );
    await tester.pumpAndSettle();
    await openServersFromDesktop(tester);
    final search = find.byType(TextField);
    final bob = find.text('bob@two.example:2222');
    expect(find.text('默认'), findsOneWidget);
    expect(find.text(server.origin), findsOneWidget);
    expect(find.text('添加服务器'), findsOneWidget);
    expect(find.text('+ SSH'), findsNothing);
    expect(bob, findsNothing);
    await tester.enterText(search, 'web');
    await tap(tester, find.text('SSH'));
    expect(find.text(server.origin), findsNothing);
    expect(find.text('添加服务器'), findsNothing);
    expect(find.text('+ SSH'), findsOneWidget);
    expect(tester.widget<TextField>(search).controller!.text, isEmpty);
    expect(bob, findsOneWidget);
    expect(
      tester.getTopLeft(find.text('B')).dy,
      lessThan(tester.getTopLeft(bob).dy),
    );
    expect(find.text('未保存密码'), findsNWidgets(2));
    expect(find.text('连接'), findsNWidgets(2));
    await tester.enterText(search, 'bob');
    await tester.pumpAndSettle();
    expect(find.textContaining('alice@'), findsNothing);
    await tap(tester, find.byTooltip('编辑 SSH 连接'));
    expect(find.text('two.example'), findsOneWidget);
    await tap(tester, find.text('关闭'));
    await tap(tester, find.text('默认'));
    expect(tester.widget<TextField>(search).controller!.text, 'web');
    expect(find.text(server.origin), findsOneWidget);
    await tap(tester, find.text('SSH'));
    expect(tester.widget<TextField>(search).controller!.text, 'bob');
    await tap(tester, find.text('连接'));
    expect(find.text('two.example'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄窗口空列表可切换标签并从 SSH 页添加连接', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(640, 520);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: DesktopHome()));
    await tester.pumpAndSettle();
    expect(find.text('还没有添加服务器'), findsOneWidget);
    await tap(tester, find.text('SSH'));
    expect(find.text('还没有添加 SSH 连接'), findsOneWidget);
    expect(find.text('添加服务器'), findsNothing);
    await tap(tester, find.text('+ SSH'));
    final fields = find.descendant(
      of: find.byType(SshDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(1), 'new.example');
    await tester.enterText(fields.at(3), 'user');
    await tap(tester, find.text('保存'));
    await tap(tester, find.text('关闭'));
    expect(find.text('user@new.example:22'), findsOneWidget);
    expect(find.byTooltip('连接'), findsOneWidget);
    expect(find.byTooltip('编辑 SSH 连接'), findsOneWidget);
    await tap(tester, find.text('默认'));
    expect(find.text('还没有添加服务器'), findsOneWidget);
    expect(find.text('user@new.example:22'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('深色窄窗口可查看完整 SSH 名称和 IPv6 地址，并使用英文连接操作', (tester) async {
    const name = 'Production backup server with a very long display name';
    const address = 'alice@[2001:db8:1:2:3:4:5:6]:2222';
    SharedPreferences.setMockInitialValues({
      'ui.language': 'en',
      'ui.dark': true,
      'ui.desktop': false,
      'ssh.profiles.v1': [
        '{"name":"$name","host":"2001:db8:1:2:3:4:5:6","port":"2222","user":"alice"}',
      ],
    });
    tester.view.physicalSize = const Size(640, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    for (final text in [name, address]) {
      await mouse.moveTo(tester.getCenter(find.text(text)));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      // The full text is also visible in the overlay while hovering.
      expect(find.text(text, findRichText: true), findsNWidgets(2));
    }
    await mouse.removePointer();
    await tester.pumpAndSettle();
    expect(find.text('Password not saved'), findsOneWidget);
    expect(find.byTooltip('Edit SSH connection'), findsOneWidget);
    await tap(tester, find.byTooltip('Connect'));
    expect(find.text('2001:db8:1:2:3:4:5:6'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
