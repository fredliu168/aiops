import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/main.dart';
import 'package:xingxun_mobile/api.dart';

void main() {
  test('连接地址和密钥校验', () {
    expect(serverUri('https://test.example/api/').path, '/api');
    expect(serverUri('http://127.0.0.1:8010').port, 8010);
    for (final s in [
      'http://example.com',
      'https://user@host',
      'https://host?key=x',
      'host',
    ]) {
      expect(() => serverUri(s), throwsFormatException);
    }
    expect(() => ServerApi('https://host', 'wrong'), throwsFormatException);
  });
  test('会话按字节和轮数截断', () {
    final history = List<Json>.generate(
      33,
      (i) => {'role': i.isEven ? 'user' : 'assistant', 'text': '问题$i'},
    );
    expect(recentMessages(history).length, 23);
    history.last['text'] = '测' * 22000;
    expect(() => recentMessages(history), throwsFormatException);
  });
  testWidgets('小屏切换页面、筛选、执行、问答和断开', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MobileApp());
    Future<void> tap(Finder f) async {
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tap(find.text('体验离线演示'));
    expect(find.text('edge-shanghai-01'), findsOneWidget);
    final tabs = find.byType(NavigationDestination);
    expect(
      tester.widgetList<NavigationDestination>(tabs).map((tab) => tab.label),
      ['服务器', 'Playground', '容器', '命令行', '影院'],
    );
    await tap(tabs.at(1));
    expect(find.byTooltip('发送'), findsOneWidget);
    await tap(find.text('容器'));
    expect(find.text('gateway'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'backup');
    await tester.pumpAndSettle();
    expect(find.text('gateway'), findsNothing);
    expect(find.text('alpine:3.21'), findsOneWidget);
    await tap(find.text('命令行'));
    await tap(find.text('连接终端'));
    expect(find.textContaining('离线演示无法连接终端'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tap(find.text('pwd'));
    await tap(find.byTooltip('执行'));
    expect(find.text('/home/demo'), findsOneWidget);
    await tap(find.text('Playground'));
    await tap(find.text('检查主机负载'));
    await tap(find.byTooltip('发送'));
    expect(find.textContaining('离线示例'), findsOneWidget);
    await tap(find.byTooltip('断开连接'));
    expect(find.text('连接服务器'), findsOneWidget);
  });
}
