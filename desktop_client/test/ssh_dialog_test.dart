import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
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
  testWidgets('校验 SSH 端口，保存不含密码，重新加载后可删除', (tester) async {
    SharedPreferences.setMockInitialValues({});
    Future<void> open() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SshDialog(key: UniqueKey())),
        ),
      );
      await tester.pumpAndSettle();
    }

    await open();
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
    await open();
    expect(find.text('alice@example.org:2222'), findsOneWidget);
    expect(tester.widget<TextField>(fields.at(4)).controller!.text, isEmpty);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(prefs.getStringList('ssh.profiles.v1'), isEmpty);
  });
}
