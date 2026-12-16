import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class McpFakeApi extends Fake implements ServerApi {
  Map<String, dynamic> status = {'configured': false};
  String? lastKey;
  int generation = 0;

  @override
  Future<bool> checkHealth() async => true;

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    switch (operation['op']) {
      case 'mcpkeystatus':
        return status;
      case 'mcpkeyset':
      case 'mcpkeyreset':
        generation++;
        final suffix = generation.toString().padLeft(3, '0');
        lastKey = 'mcp_$suffix${'a' * 61}';
        status = {
          'configured': true,
          'preview': 'mcp_$suffix...aaaa',
          'created_at': 1760000000,
          'expires_at': 1760086400,
          'expired': false,
          'last_used_at': null,
        };
        return {'key': lastKey, 'status': status};
      case 'mcpkeyexpiry':
        return status;
      case 'mcpkeydelete':
        status = {'configured': false};
        return {'deleted': true, 'status': status};
      default:
        throw StateError('Unexpected operation $operation');
    }
  }

  @override
  void close() {}
}

void main() {
  testWidgets('Windows Dock 可在连接前复制带路径的 MCP 地址、JSON 和 PowerShell 命令', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const profile = ServerProfile(
      id: 'demo',
      name: 'Test',
      origin: "https://example.com:9100/team's/ops/",
      rememberSecret: true,
    );
    SharedPreferences.setMockInitialValues({
      'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
    });
    FlutterSecureStorage.setMockInitialValues({'server-key-demo': 'private'});
    final messenger = tester.binding.defaultBinaryMessenger;
    var clipboard = '';
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final probeKeys = <String>[];
    await tester.pumpWidget(
      XingxunDesktopApp(
        createApi: (_, key) {
          probeKeys.add(key);
          return McpFakeApi();
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('dock-system')));
    await tester.pumpAndSettle();
    expect(probeKeys, hasLength(1));
    expect(probeKeys.single, isNot('private'));
    const endpoint = "https://example.com:9100/team's/ops/mcp";
    expect(find.text(endpoint), findsOneWidget);
    await tester.tap(find.text('复制地址'));
    await tester.pumpAndSettle();
    expect(clipboard, endpoint);
    await tester.tap(find.text('复制模板'));
    await tester.pumpAndSettle();
    final config = jsonDecode(clipboard)['mcpServers']['xingxun'];
    expect(config['url'], endpoint);
    expect(config['headers']['Authorization'], 'Bearer <MCP_KEY>');
    await tester.tap(find.text('Claude Code'));
    await tester.pumpAndSettle();
    expect(find.textContaining('PowerShell'), findsOneWidget);
    await tester.tap(find.text('复制模板'));
    await tester.pumpAndSettle();
    expect(
      clipboard,
      "claude mcp add --transport http xingxun "
      "'https://example.com:9100/team''s/ops/mcp' "
      "--header 'Authorization: Bearer <MCP_KEY>'",
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('MCP 密钥可以生成、重置和删除', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = McpFakeApi();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: McpAccessDialog(
            server: const ServerProfile(
              id: 'test',
              name: '测试服务器',
              origin: 'https://example.com',
            ),
            api: api,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('尚未设置 MCP 访问密钥'), findsOneWidget);
    expect(find.text('https://example.com/mcp'), findsOneWidget);

    await tester.tap(find.text('生成访问密钥'));
    await tester.pumpAndSettle();
    expect(find.textContaining('完整密钥只显示这一次'), findsOneWidget);
    expect(find.text(api.lastKey!), findsOneWidget);
    expect(find.textContaining('AI 可以使用此密钥访问服务器'), findsOneWidget);

    final first = api.lastKey;
    await tester.tap(find.text('重置密钥'));
    await tester.pumpAndSettle();
    expect(find.text('重置访问密钥？'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text(first!), findsNothing);
    expect(find.text(api.lastKey!), findsOneWidget);

    await tester.tap(find.text('删除密钥'));
    await tester.pumpAndSettle();
    expect(find.text('删除访问密钥？'), findsOneWidget);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.textContaining('尚未设置 MCP 访问密钥'), findsOneWidget);
    expect(find.text(api.lastKey!), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
