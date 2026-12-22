import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

const storage = FlutterSecureStorage();
const rememberLabel = '在本机安全存储中保存密码';
const startupLabel = '启动客户端时自动连接';

Future<void> tapText(WidgetTester tester, String label) async {
  final target = find.text(label).last;
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> openDialog(WidgetTester tester, {int index = -1}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SshDialog(key: UniqueKey(), initialIndex: index),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> addProfile(
  WidgetTester tester,
  String host,
  String password, {
  bool startup = false,
}) async {
  await openDialog(tester);
  final fields = find.byType(TextField);
  await tester.enterText(fields.at(1), host);
  await tester.enterText(fields.at(3), 'alice');
  await tester.enterText(fields.at(4), password);
  if (startup) await tapText(tester, startupLabel);
  await tapText(tester, '保存');
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets('已保存的 SSH 主机出现在服务器列表，点击时加载对应配置', (tester) async {
    SharedPreferences.setMockInitialValues({
      'ssh.profiles.v1': [
        '{"name":"A","host":"one.example","port":"22","user":"alice"}',
        '{"name":"B","host":"two.example","port":"2222","user":"bob"}',
      ],
    });
    await tester.pumpWidget(const MaterialApp(home: DesktopHome()));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('bob@two.example:2222'));
    await tester.pumpAndSettle();
    expect(find.text('two.example'), findsOneWidget);
    expect(find.text('bob'), findsOneWidget);
    expect(find.text('2222'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+ SSH'));
    await tester.pumpAndSettle();
    expect(find.text('bob'), findsNothing);
    expect(find.text('22'), findsOneWidget);
  });
  testWidgets('校验 SSH 端口，密码仅写入安全存储，删除连接时清除密码', (tester) async {
    await openDialog(tester);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(1), 'example.org');
    await tester.enterText(fields.at(2), '65536');
    await tester.enterText(fields.at(3), 'alice');
    await tester.enterText(fields.at(4), 'temporary');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('65535'), findsOneWidget);
    await tester.enterText(fields.at(2), '2222');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getStringList('ssh.profiles.v1')!.single,
      isNot(contains('temporary')),
    );
    expect((await storage.readAll()).values.single, 'temporary');
    await openDialog(tester, index: 0);
    expect(find.text('alice@example.org:2222'), findsOneWidget);
    expect(tester.widget<TextField>(fields.at(4)).controller!.text, isEmpty);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(prefs.getStringList('ssh.profiles.v1'), isEmpty);
    expect(await storage.readAll(), isEmpty);
  });

  testWidgets('同一账号的不同连接独立保存，改名保留，改密码替换，取消记住后清除', (tester) async {
    await addProfile(tester, 'demo.example', 'first secret');
    await addProfile(tester, 'demo.example', 'other secret');
    final fields = find.byType(TextField);
    await openDialog(tester, index: 0);
    await tester.enterText(fields.first, 'primary');
    await tapText(tester, '保存');
    expect(
      (await storage.readAll()).values,
      unorderedEquals(['first secret', 'other secret']),
    );
    await tester.enterText(fields.at(4), '  updated secret  ');
    await tapText(tester, '保存');
    expect(
      (await storage.readAll()).values,
      unorderedEquals(['  updated secret  ', 'other secret']),
    );
    await tapText(tester, rememberLabel);
    await tapText(tester, '保存');
    expect((await storage.readAll()).values.single, 'other secret');
    await openDialog(tester, index: 0);
    expect(find.text(startupLabel), findsNothing);
    await tester.enterText(fields.at(4), 'one-time');
    await tapText(tester, '保存');
    expect((await storage.readAll()).values.single, 'other secret');
  });

  testWidgets('修改主机、端口或用户名不能复用原密码', (tester) async {
    await addProfile(tester, 'demo.example', 'stored secret');
    for (final change in {1: 'other.example', 2: '2222', 3: 'bob'}.entries) {
      await openDialog(tester, index: 0);
      await tester.enterText(
        find.byType(TextField).at(change.key),
        change.value,
      );
      await tapText(tester, '保存并连接');
      expect(find.text('请输入密码'), findsOneWidget);
    }
    await tapText(tester, '保存');
    expect(await storage.readAll(), isEmpty);
  });

  testWidgets('已保存密码的连接可以单独编辑，点击记录自动读取，密码丢失时可重新输入', (tester) async {
    await addProfile(tester, 'demo.example', 'secret value');
    await tester.pumpWidget(const MaterialApp(home: DesktopHome()));
    await tester.pumpAndSettle();
    expect(find.byType(SshDialog), findsNothing);
    expect(find.text('已保存密码'), findsOneWidget);
    expect(find.text('secret value'), findsNothing);
    await tester.tap(find.byTooltip('编辑 SSH 连接'));
    await tester.pumpAndSettle();
    expect(find.text('密码（留空沿用已保存的密码）'), findsOneWidget);
    expect(find.text('secret value'), findsNothing);
    await tapText(tester, '关闭');
    FlutterSecureStorage.setMockInitialValues({});
    await tapText(tester, 'alice@demo.example:22');
    expect(find.text('找不到已保存的密码，请重新输入。'), findsOneWidget);
  });

  testWidgets('仅对选定的 SSH 连接执行启动登录，篡改主机后读不到原密码', (tester) async {
    await addProfile(tester, 'one.example', 'first secret', startup: true);
    await addProfile(tester, 'two.example', 'second secret', startup: true);
    final prefs = await SharedPreferences.getInstance();
    final rows = prefs.getStringList('ssh.profiles.v1')!;
    expect(jsonDecode(rows.first)['connectOnStartup'], isNot(true));
    expect(jsonDecode(rows.last)['connectOnStartup'], isTrue);
    rows[1] = rows[1].replaceFirst('two.example', 'changed.example');
    await prefs.setStringList('ssh.profiles.v1', rows);
    await tester.pumpWidget(const MaterialApp(home: DesktopHome()));
    await tester.pumpAndSettle();
    expect(find.text('changed.example'), findsOneWidget);
    expect(find.text('找不到已保存的密码，请重新输入。'), findsOneWidget);
    expect((await storage.readAll()).length, 2);
    await tapText(tester, '关闭');
    expect(find.text('启动时自动连接'), findsOneWidget);
    expect(find.text('已保存密码'), findsOneWidget);
    expect(find.byTooltip('已连接'), findsNothing);
  });

  testWidgets('安全存储拒绝写入时不保存密码或伪造成功状态', (tester) async {
    FlutterSecureStorage.setMockInitialValues(const {});
    await addProfile(tester, 'demo.example', 'private password');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('ssh.profiles.v1'), isNull);
    expect(find.textContaining('无法保存 SSH 配置'), findsOneWidget);
    expect(await storage.readAll(), isEmpty);
    await tapText(tester, rememberLabel);
    await tapText(tester, '保存');
    expect(
      prefs.getStringList('ssh.profiles.v1')!.single,
      isNot(contains('private password')),
    );
    expect(await storage.readAll(), isEmpty);
  });
}
