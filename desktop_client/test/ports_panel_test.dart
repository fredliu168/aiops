import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

class FirewallApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  final writes = <String>[];
  bool active = true, running = true;
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    final command = op['command'] as String;
    var output = '';
    if (command.contains('ss -lntup')) output = 'tcp LISTEN 0 128 *:22 *:*';
    if (command.contains('ufw status numbered')) {
      output = 'Status: ${active ? 'active' : 'inactive'}';
    }
    if (command.contains('systemctl stop')) running = false;
    if (command.contains('systemctl start')) running = true;
    if (command.contains('systemctl show')) {
      output =
          'Id=ssh.socket\nLoadState=loaded\nActiveState=${running ? 'active' : 'inactive'}\nUnitFileState=enabled\n\nId=ssh.service\nLoadState=loaded\nActiveState=${running ? 'active' : 'inactive'}';
    }
    if (command.contains('ufw prepend') ||
        command.contains('systemctl stop') ||
        command.contains('systemctl start')) {
      writes.add(command);
    }
    return {'code': 0, 'stdout': output};
  }
}

void main() {
  testWidgets('验证范围和来源，应用前确认，防火墙停用时通过 systemd 启停 SSH', (tester) async {
    Future<void> advance() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
    }

    final api = FirewallApi();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PortsPanel(api: api)),
      ),
    );
    await advance();
    expect(find.text('服务状态 · 运行中'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(TextField, '端口或范围'),
      '8000-8010',
    );
    final from = find.widgetWithText(TextField, '来源 IP / CIDR，留空为任意');
    await tester.enterText(from, 'invalid');
    await tester.tap(find.text('允许'));
    await advance();
    expect(api.writes, isEmpty);
    await tester.enterText(from, '10.0.0.0/8');
    await tester.tap(find.text('允许'));
    await advance();
    expect(api.writes, isEmpty);
    await tester.tap(find.text('应用'));
    await advance();
    expect(
      api.writes.single,
      contains('allow in proto tcp from 10.0.0.0/8 to any port 8000:8010'),
    );
    await tester.ensureVisible(find.text('阻止端口'));
    await tester.tap(find.text('阻止端口'));
    await advance();
    await tester.tap(find.text('取消'));
    await advance();
    expect(api.writes, hasLength(1));
    await tester.tap(find.text('阻止端口'));
    await advance();
    api.active = false;
    await tester.tap(find.text('应用'));
    await advance();
    expect(
      api.writes.last,
      contains('deny in proto tcp from any to any port 22'),
    );
    for (final action in ['停止', '启动']) {
      final button = find.text('$action SSH 服务');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await advance();
      expect(api.writes, hasLength(action == '停止' ? 2 : 3));
      await tester.tap(find.text(action));
      await advance();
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
