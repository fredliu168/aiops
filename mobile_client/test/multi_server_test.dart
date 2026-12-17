import 'dart:async';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/api.dart';
import 'package:xingxun_mobile/main.dart';
import 'package:xingxun_mobile/network_traffic.dart';
import 'package:xingxun_mobile/server_profiles.dart';
import 'package:xterm/xterm.dart' as xt;

const _east = 'https://ops.example.test/east';
const _west = 'https://ops.example.test/west';
final _eastKey = 'ab' * 32, _westKey = 'cd' * 32;

class _UnavailableStore extends ServerProfileStore {
  @override
  Future<void> save(ServerProfile profile) async {
    throw StateError('keychain unavailable');
  }
}

class _Terminal implements TerminalSession {
  final done = Completer<int?>();
  final inputs = <String>[];
  late ValueChanged<String> write;

  @override
  Future<int?> run({
    required int columns,
    required int rows,
    required VoidCallback onConnected,
    required ValueChanged<String> onOutput,
  }) {
    write = onOutput;
    onConnected();
    return done.future;
  }

  @override
  void input(String data) => inputs.add(data);
  @override
  void resize(int columns, int rows) {}
  @override
  void close() => done.complete();
}

class _Server extends Fake implements ServerApi {
  _Server(this.address, this.secret, this.ignoresCertificate);
  final String address, secret;
  @override
  final bool ignoresCertificate;
  int checks = 0, samples = 0, closes = 0;
  final terminals = <_Terminal>[];

  @override
  TerminalSession openTerminal() {
    final terminal = _Terminal();
    terminals.add(terminal);
    return terminal;
  }

  @override
  Future<dynamic> call(Map<String, Object?> operation) async {
    if (operation['op'] == 'serverstatus') {
      checks++;
      if (secret != (address == _east ? _eastKey : _westKey)) {
        throw StateError('密钥不匹配');
      }
      return {
        ...sampleHost,
        'host': address == _east ? 'node-east' : 'node-west',
      };
    }
    expect(operation, {'op': 'shell', 'command': trafficCommand});
    samples++;
    return {
      'code': 0,
      'stdout': '${samples * 3}.00 0.00\neth0: 1 0 0 0 0 0 0 0 2 0',
    };
  }

  @override
  void close() => closes++;
}

void main() {
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  final servers = <_Server>[];
  final fields = find.byType(TextField);
  final switcher = find.byTooltip('切换服务器');
  final disconnect = find.byTooltip('断开连接');
  const store = ServerProfileStore();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    servers.clear();
  });

  Future<void> start(
    WidgetTester tester, {
    ServerProfileStore profiles = store,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Login(
          profiles: profiles,
          createApi: (address, secret, {bool allowInvalidCertificate = false}) {
            final api = _Server(address, secret, allowInvalidCertificate);
            servers.add(api);
            return api;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> connect(
    WidgetTester tester,
    String address,
    String key, {
    String? name,
    bool ignoreCertificate = false,
  }) async {
    await tester.enterText(fields.first, address);
    await tester.pumpAndSettle();
    if (name != null) {
      await tap(tester, find.text('保存到本机'));
      await tester.enterText(fields.at(1), name);
    }
    await tester.enterText(fields.last, key);
    if (ignoreCertificate) await tap(tester, find.text('忽略 HTTPS 证书验证'));
    await tap(tester, find.text('连接'));
  }

  Future<void> choose(WidgetTester tester, String name) async {
    await tap(tester, switcher);
    await tap(tester, find.text(name));
  }

  List<String> contents(WidgetTester tester) => [
    for (final field in tester.widgetList<TextField>(fields))
      field.controller!.text,
  ];

  testWidgets('按完整地址区分会话，只采样当前服务器，切换和断开保留另一台的页面与草稿', (tester) async {
    await start(tester);
    await connect(tester, _east, _eastKey, name: '东区', ignoreCertificate: true);
    final east = servers.single;
    expect(east.ignoresCertificate, isTrue);
    expect(find.text('node-east'), findsOneWidget);
    await choose(tester, '添加服务器');
    expect(contents(tester), ['', '']);
    await connect(tester, _west, _westKey, name: '西区');
    final west = servers.last;
    expect(west.ignoresCertificate, isFalse);
    expect(find.text('node-west'), findsOneWidget);
    final paused = (east.checks, east.samples);
    await tester.pump(const Duration(seconds: 12));
    await tester.pumpAndSettle();
    expect((east.checks, east.samples), paused);
    expect(west.checks, greaterThan(1));
    expect(west.samples, greaterThan(1));

    await tap(tester, find.text('Playground'));
    await tester.enterText(fields, '西区草稿');
    await choose(tester, '东区');
    expect(find.text('node-east'), findsOneWidget);
    await tap(tester, find.text('Playground'));
    expect(contents(tester), ['']);
    await tester.enterText(fields, '东区草稿');
    await choose(tester, '西区');
    expect(contents(tester), ['西区草稿']);
    expect(servers, hasLength(2));
    await tap(tester, disconnect);
    expect((east.closes, west.closes), (0, 1));
    expect(contents(tester), ['东区草稿']);
    await tap(tester, disconnect);
    expect((east.closes, west.closes), (1, 1));
    expect(find.text('连接服务器'), findsOneWidget);
  }, variant: ios);

  testWidgets('切换终端保留各自的输入输出，系统返回确认后只结束当前终端', (tester) async {
    Future<void> open() async {
      await tap(tester, find.text('命令行'));
      await tap(tester, find.text('连接终端'));
      expect(find.text('已连接'), findsOneWidget);
    }

    String output() => tester
        .widget<xt.TerminalView>(find.byType(xt.TerminalView))
        .terminal
        .buffer
        .getText();

    await start(tester);
    await connect(tester, _east, _eastKey, name: '东区');
    await choose(tester, '添加服务器');
    await connect(tester, _west, _westKey, name: '西区');
    await open();
    final west = servers.last.terminals.single;
    west.write('west-output\r\n');
    await tap(tester, find.text('Tab'));
    await choose(tester, '东区');
    await open();
    final east = servers.first.terminals.single;
    east.write('east-output\r\n');
    west.write('west-background\r\n');
    await tap(tester, find.text('Esc'));
    expect(output(), contains('east-output'));
    expect(output(), isNot(contains('west-')));
    await choose(tester, '西区');
    expect(output(), contains('west-output'));
    expect(output(), contains('west-background'));
    expect(output(), isNot(contains('east-output')));
    expect(west.inputs, ['\t']);
    expect(east.inputs, ['\x1b']);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('断开终端？'), findsOneWidget);
    expect(west.done.isCompleted, isFalse);
    await tap(tester, find.text('确认断开'));
    expect(find.text('连接终端'), findsOneWidget);
    expect(west.done.isCompleted, isTrue);
    expect(east.done.isCompleted, isFalse);
    expect(servers.map((api) => api.closes), [0, 0]);
    await choose(tester, '东区');
    expect(output(), contains('east-output'));
    expect(servers.map((api) => api.terminals.length), [1, 1]);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(east.done.isCompleted, isTrue);
  }, variant: ios);

  testWidgets('重启后按需载入保存的密钥，证书例外不持久化，改地址不沿用密钥', (tester) async {
    await start(tester);
    await connect(tester, _east, _eastKey, name: '东区', ignoreCertificate: true);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(servers.single.closes, 1);
    await start(tester);
    expect(servers, hasLength(1));
    await tap(tester, find.text('我的服务器'));
    await tap(tester, find.text('东区'));
    expect(contents(tester), [_east, '东区', _eastKey]);
    expect(tester.widget<TextField>(fields.last).obscureText, isTrue);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    await tester.enterText(fields.first, _west);
    await tester.pumpAndSettle();
    expect(contents(tester).last, isEmpty);
  }, variant: ios);

  testWidgets('移除已载入的服务器会清空表单密钥，并保留其他服务器', (tester) async {
    await store.save(
      ServerProfile(name: '东区', address: _east, secret: _eastKey),
    );
    await store.save(
      ServerProfile(name: '西区', address: _west, secret: _westKey),
    );
    await start(tester);
    await tap(tester, find.text('我的服务器'));
    await tap(tester, find.text('东区'));
    expect(contents(tester).last, _eastKey);
    await tap(tester, find.text('我的服务器'));
    await tap(
      tester,
      find.descendant(
        of: find.widgetWithText(ListTile, '东区'),
        matching: find.byTooltip('移除已保存的服务器'),
      ),
    );
    await tap(tester, find.text('移除'));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(contents(tester), ['', '']);
    final remaining = (await store.load()).single;
    expect((remaining.address, remaining.secret), (_west, _westKey));
    expect(servers, isEmpty);
  }, variant: ios);

  testWidgets('钥匙串写入失败时提示用户，并保留已通过认证的连接', (tester) async {
    await start(tester, profiles: _UnavailableStore());
    await connect(tester, _east, _eastKey, name: '东区');
    expect(find.text('已连接，未保存'), findsOneWidget);
    await tap(tester, find.text('知道了'));
    expect(find.text('node-east'), findsOneWidget);
    expect(servers.single.closes, 0);
    expect(await store.load(), isEmpty);
    await tap(tester, disconnect);
    expect(servers.single.closes, 1);
  }, variant: ios);

  testWidgets('添加失败不覆盖已连接会话，临时连接和认证失败均不保存', (tester) async {
    await start(tester);
    await connect(tester, _east, _eastKey);
    await choose(tester, '添加服务器');
    await connect(tester, '$_east/', _eastKey);
    expect(find.textContaining('该服务器已连接'), findsOneWidget);
    expect(servers.single.closes, 0);
    await connect(tester, _west, _eastKey, name: '西区');
    expect(find.textContaining('密钥不匹配'), findsOneWidget);
    expect(servers.map((api) => api.closes), [0, 1]);
    expect(await store.load(), isEmpty);
    await tester.enterText(fields.last, _westKey);
    await tap(tester, find.text('连接'));
    expect(find.text('node-west'), findsOneWidget);
    await tap(tester, disconnect);
    expect(find.text('node-east'), findsOneWidget);
    await tap(tester, disconnect);
    expect(servers.map((api) => api.closes), [1, 1, 1]);
    expect((await store.load()).single.address, _west);
  }, variant: ios);
}
