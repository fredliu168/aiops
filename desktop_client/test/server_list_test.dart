import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_chrome_test.dart' show DesktopApi;
import 'support/desktop.dart';

void main() {
  testWidgets('服务器列表按名称和地址筛选，清除后可打开操作菜单', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final longUrl = 'https://one.example/${'abcdefghij' * 25}';
    SharedPreferences.setMockInitialValues({
      'ui.desktop': true,
      'xingxun.desktop.servers.v1': jsonEncode([
        ServerProfile(id: 'a', name: 'Alpha', origin: longUrl).toJson(),
        const ServerProfile(
          id: 'b',
          name: 'Beta',
          origin: 'https://two.example',
        ).toJson(),
      ]),
    });
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(
      XingxunDesktopApp(createApi: (p, _) => DesktopApi(p)),
    );
    await tester.pumpAndSettle();
    await openServersFromDesktop(tester);
    expect(
      tester.getSize(find.text(longUrl)).height,
      greaterThan(tester.getSize(find.text('https://two.example')).height),
    );
    expect(find.byIcon(Icons.login_rounded), findsNWidgets(2));
    final field = find.byType(TextField).hitTestable();
    await tester.enterText(field, 'ALPHA');
    await tester.pumpAndSettle();
    expect(find.text(longUrl), findsOneWidget);
    expect(find.text('https://two.example'), findsNothing);
    await tester.enterText(field, 'two.example');
    await tester.pumpAndSettle();
    expect(find.text('https://two.example'), findsOneWidget);
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('点击连接管理'), findsNWidgets(2));
    await tester.tap(find.byTooltip('更多操作').hitTestable().first);
    await tester.pumpAndSettle();
    expect(find.text('编辑服务器'), findsOneWidget);
    expect(find.text('删除服务器'), findsOneWidget);
  });
}
