import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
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
