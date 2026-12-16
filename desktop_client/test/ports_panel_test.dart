import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

class FirewallApi extends Fake implements ServerApi {
  final writes = <String>[];
  String listeners = 'tcp LISTEN 0 128 *:22 *:*';
  int statusReads = 0;
  String rules = '';
  bool skipPrepend = false;
  bool active = true, running = true;
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    final command = op['command'] as String;
    var output = '';
    if (command.contains('ss -lntup')) output = listeners;
    if (command.contains('ufw status numbered')) {
      statusReads++;
      output = active ? 'Status: active\n$rules' : 'Status: inactive';
    }
    final write = RegExp(
      r'ufw (?:prepend )?(allow|deny) in proto (tcp|udp) from any to any port (\d+)',
    ).firstMatch(command);
    if (skipPrepend && command.contains('ufw prepend')) {
      output = 'Skipping inserting existing rule';
    } else if (write != null) {
      rules =
          '[ 1] ${write[3]}/${write[2]} ${write[1]!.toUpperCase()} IN Anywhere';
      output = 'Rule updated';
    }
    if (command.contains('systemctl stop')) running = false;
    if (command.contains('systemctl start')) running = true;
    if (command.contains('systemctl show')) {
      output =
          'Id=ssh.socket\nLoadState=loaded\nActiveState=${running ? 'active' : 'inactive'}\nUnitFileState=enabled\n\nId=ssh.service\nLoadState=loaded\nActiveState=${running ? 'active' : 'inactive'}';
    }
    if (command.contains('ufw prepend') ||
        command.contains('ufw allow') ||
        command.contains('ufw deny') ||
        command.contains('systemctl stop') ||
        command.contains('systemctl start')) {
      writes.add(command);
    }
    return {'code': 0, 'stdout': output};
  }
}

void main() {
  Future<void> advance(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
  }

  Future<void> openPanel(WidgetTester tester, FirewallApi api) async {
    await tester.binding.setSurfaceSize(const Size(1000, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PortsPanel(api: api)),
      ),
    );
    await advance(tester);
  }

  testWidgets('监听行按协议和端口开关，确认后刷新，不读取或覆盖下方表单', (tester) async {
    final api = FirewallApi()
      ..listeners = '''
tcp LISTEN 0 128 0.0.0.0:8080 *:* users:(("web",pid=37,fd=5))
udp6 UNCONN 0 0 [::]:5353 [::]:*''';
    await openPanel(tester, api);
    final ports = find.widgetWithText(TextField, '端口或范围');
    final from = find.widgetWithText(TextField, '来源 IP / CIDR，留空为任意');
    await tester.enterText(ports, '9000-9010');
    await tester.enterText(from, '10.0.0.0/8');
    final open = find.byKey(const ValueKey('port-open-tcp-8080'));
    final close = find.byKey(const ValueKey('port-close-udp-5353'));
    await tester.tap(open);
    await advance(tester);
    expect(find.textContaining('TCP 8080'), findsWidgets);
    await tester.tap(find.text('取消'));
    await advance(tester);
    expect(api.writes, isEmpty);

    for (final (button, expected) in [
      (open, 'ufw prepend allow in proto tcp from any to any port 8080'),
      (close, 'ufw prepend deny in proto udp from any to any port 5353'),
    ]) {
      final writes = api.writes.length;
      final reads = api.statusReads;
      await tester.tap(button);
      await advance(tester);
      expect(api.writes, hasLength(writes));
      await tester.tap(find.text('应用'));
      await advance(tester);
      expect(api.writes, hasLength(writes + 1));
      expect(api.writes.last, contains(expected));
      expect(api.statusReads, greaterThan(reads));
      expect(find.text(button == open ? '放行' : '阻止'), findsOneWidget);
    }
    expect(tester.widget<TextField>(ports).controller!.text, '9000-9010');
    expect(tester.widget<TextField>(from).controller!.text, '10.0.0.0/8');
  });

  testWidgets('窄窗口合并同端口的多个地址，区分协议、混合规则和指定来源', (tester) async {
    final api = FirewallApi()
      ..listeners = '''
tcp LISTEN 0 128 0.0.0.0:8080 *:*
tcp6 LISTEN 0 128 [::]:8080 *:*
udp UNCONN 0 0 *:8080 *:*'''
      ..rules = '''
[ 1] 8080/tcp ALLOW IN Anywhere
[ 2] 8080/tcp (v6) DENY IN Anywhere (v6)
[ 3] 8080/udp ALLOW IN 192.0.2.0/24
[ 4] 8080/udp ALLOW OUT Anywhere''';
    await openPanel(tester, api);
    await tester.binding.setSurfaceSize(const Size(380, 900));
    await advance(tester);
    expect(find.byKey(const ValueKey('port-open-tcp-8080')), findsOneWidget);
    expect(find.byKey(const ValueKey('port-open-udp-8080')), findsOneWidget);
    expect(find.textContaining('0.0.0.0, [::]'), findsOneWidget);
    expect(find.text('混合'), findsOneWidget);
    expect(find.text('放行'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已有反向规则时更新原规则并显示实际放行状态', (tester) async {
    final api = FirewallApi()
      ..listeners = 'tcp LISTEN 0 128 *:8080 *:*'
      ..rules = '[ 1] 8080/tcp DENY IN Anywhere'
      ..skipPrepend = true;
    await openPanel(tester, api);
    await tester.tap(find.byKey(const ValueKey('port-open-tcp-8080')));
    await advance(tester);
    expect(api.writes, isEmpty);
    await tester.tap(find.text('应用'));
    await advance(tester);
    expect(api.writes, [
      contains('ufw prepend allow in proto tcp from any to any port 8080'),
      contains('ufw allow in proto tcp from any to any port 8080'),
    ]);
    expect(find.text('放行'), findsOneWidget);
  });

  testWidgets('关闭 SSH 监听端口会提示连接风险，取消后不写入', (tester) async {
    final api = FirewallApi();
    await openPanel(tester, api);
    await tester.tap(find.byKey(const ValueKey('port-close-tcp-22')));
    await advance(tester);
    expect(find.textContaining('新的 SSH 连接'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await advance(tester);
    expect(api.writes, isEmpty);
  });

  testWidgets('无效监听端口和未启用 UFW 的监听行不能修改规则', (tester) async {
    final api = FirewallApi()
      ..listeners = '''
tcp6 LISTEN 0 128 [::]:8443 [::]:*
tcp LISTEN 0 128 *:0 *:*
tcp LISTEN 0 128 *:65536 *:*
tcp LISTEN 0 128 *:123abc *:*''';
    await openPanel(tester, api);
    for (final action in ['open', 'close']) {
      for (final port in ['0', '65536', '123abc', '123']) {
        expect(find.byKey(ValueKey('port-$action-tcp-$port')), findsNothing);
      }
      final button = find.byKey(ValueKey('port-$action-tcp-8443'));
      expect(tester.widget<TextButton>(button).onPressed, isNotNull);
    }
    api.active = false;
    await tester.tap(find.byTooltip('刷新端口与规则'));
    await advance(tester);
    for (final action in ['open', 'close']) {
      final button = find.byKey(ValueKey('port-$action-tcp-8443'));
      expect(tester.widget<TextButton>(button).onPressed, isNull);
    }
    expect(api.writes, isEmpty);
  });

  testWidgets('验证范围和来源，应用前确认，防火墙停用时通过 systemd 启停 SSH', (tester) async {
    final api = FirewallApi();
    await openPanel(tester, api);
    expect(find.text('服务状态 · 运行中'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextField, '端口或范围'),
      '8000-8010',
    );
    final from = find.widgetWithText(TextField, '来源 IP / CIDR，留空为任意');
    await tester.enterText(from, 'invalid');
    await tester.tap(find.text('允许'));
    await advance(tester);
    expect(api.writes, isEmpty);
    await tester.enterText(from, '10.0.0.0/8');
    await tester.tap(find.text('允许'));
    await advance(tester);
    expect(api.writes, isEmpty);
    await tester.tap(find.text('应用'));
    await advance(tester);
    expect(
      api.writes.single,
      contains('allow in proto tcp from 10.0.0.0/8 to any port 8000:8010'),
    );
    await tester.ensureVisible(find.text('阻止端口'));
    await tester.tap(find.text('阻止端口'));
    await advance(tester);
    await tester.tap(find.text('取消'));
    await advance(tester);
    expect(api.writes, hasLength(1));
    await tester.tap(find.text('阻止端口'));
    await advance(tester);
    api.active = false;
    await tester.tap(find.text('应用'));
    await advance(tester);
    expect(
      api.writes.last,
      contains('deny in proto tcp from any to any port 22'),
    );
    for (final action in ['停止', '启动']) {
      final button = find.text('$action SSH 服务');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await advance(tester);
      expect(api.writes, hasLength(action == '停止' ? 2 : 3));
      await tester.tap(find.text(action));
      await advance(tester);
      expect(
        find.text(action == '停止' ? '服务状态 · 已停止' : '服务状态 · 运行中'),
        findsOneWidget,
      );
      expect(
        api.writes.last,
        contains(
          action == '停止'
              ? 'systemctl stop ssh.socket ssh.service'
              : 'systemctl start ssh.socket',
        ),
      );
    }
  });
}
