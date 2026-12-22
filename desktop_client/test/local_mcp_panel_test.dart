import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

Future<void> openLocalMcp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('dock-system')));
  await tester.pumpAndSettle();
  expect(find.text('本地 MCP 服务'), findsOneWidget);
}

Future<void> tapControl(WidgetTester tester, Finder control) async {
  await tester.ensureVisible(control);
  await tester.pumpAndSettle();
  await tester.tap(control);
  await tester.pumpAndSettle();
}

void main() {
  const storage = FlutterSecureStorage();
  setUp(() {
    SharedPreferences.setMockInitialValues({
      'ssh.profiles.v1': [
        for (final id in ['one', 'two'])
          jsonEncode({
            'name': id,
            'host': 'test.example',
            'port': '22',
            'user': 'tester',
            'credentialId': id,
          }),
      ],
    });
    FlutterSecureStorage.setMockInitialValues({
      'ssh-password-fixture': 'private ssh password',
    });
  });
  testWidgets(
    'SSH grants persist per profile, copy includes only the local key, rotation and deletion invalidate it',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      var clipboard = '';
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = call.arguments['text'];
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await openLocalMcp(tester);
      expect(find.textContaining('127.0.0.1:18765/mcp'), findsOneWidget);
      expect(find.text('只读'), findsNothing);
      final toggle = find.byKey(const ValueKey('local-mcp-switch'));
      expect(tester.widget<Switch>(toggle).onChanged, isNull);
      await tapControl(tester, find.text('生成访问密钥'));
      expect(tester.widget<Switch>(toggle).onChanged, isNotNull);
      expect(tester.widget<Switch>(toggle).value, false);
      final check = find.byType(Checkbox);
      expect(check, findsNWidgets(2));
      await tapControl(tester, check.first);
      expect(find.text('只读'), findsOneWidget);
      Map<String, dynamic> settings(Map<String, String> data) =>
          jsonDecode(data['xingxun.local-mcp.v1']!);
      final first = settings(await storage.readAll());
      expect(first['grants'].values.single, false);
      await tapControl(tester, find.text('读写'));
      expect(settings(await storage.readAll())['grants'].values.single, true);
      await tapControl(tester, find.text('复制 MCP 配置'));
      final entry = jsonDecode(clipboard)['mcpServers']['xingxun-ssh'];
      expect(entry['url'], 'http://127.0.0.1:18765/mcp');
      expect(entry['type'], 'http');
      expect(entry['headers']['Authorization'], 'Bearer ${first['key']}');
      expect(clipboard, isNot(contains('test.example')));
      expect(clipboard, isNot(contains('private ssh password')));
      expect(find.textContaining(first['key']), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys()) {
        expect(prefs.get(key).toString(), isNot(contains(first['key'])));
      }
      await tapControl(tester, find.text('星巡服务端'));
      expect(find.text('本地 MCP 服务'), findsNothing);
      await tapControl(tester, find.text('本地 SSH'));
      await tester.pumpWidget(const SizedBox());
      await openLocalMcp(tester);
      expect(tester.widget<Checkbox>(check.first).value, true);
      expect(tester.widget<Checkbox>(check.last).value, false);
      expect(tester.widget<Switch>(toggle).value, false);
      await tapControl(tester, check.first);
      expect(settings(await storage.readAll())['grants'], isEmpty);
      await tapControl(tester, find.text('重新生成'));
      await tapControl(tester, find.text('重新生成').last);
      expect(settings(await storage.readAll())['key'], isNot(first['key']));
      await tapControl(tester, find.text('删除'));
      await tapControl(tester, find.text('删除').last);
      expect(settings(await storage.readAll())['key'], isNull);
      expect(tester.widget<Switch>(toggle).onChanged, isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('storage failure keeps service off and does not expose a key', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues(const {});
    await openLocalMcp(tester);
    await tapControl(tester, find.text('生成访问密钥'));
    expect(find.textContaining('本机安全存储权限'), findsOneWidget);
    expect(
      tester
          .widget<Switch>(find.byKey(const ValueKey('local-mcp-switch')))
          .onChanged,
      isNull,
    );
    expect(await storage.readAll(), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'grant follows the saved account, never a changed host or password',
    (tester) async {
      await openLocalMcp(tester);
      final check = find.byType(Checkbox);
      await tapControl(tester, check.first);
      await tapControl(tester, check.last);
      await tester.pumpWidget(const SizedBox());
      final prefs = await SharedPreferences.getInstance();
      final rows = prefs.getStringList('ssh.profiles.v1')!;
      rows[0] = rows[0].replaceFirst('test.example', 'different.example');
      rows[1] = rows[1].replaceFirst(
        '"credentialId":"two"',
        '"credentialId":"rotated"',
      );
      await prefs.setStringList('ssh.profiles.v1', rows);
      await openLocalMcp(tester);
      expect(tester.widget<Checkbox>(check.first).value, false);
      expect(tester.widget<Checkbox>(check.last).value, false);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
