import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/main.dart';

const _address = 'https://ops.example.test:8443/api';
const _partial = '0a1bc2';
final _key = 'ab' * 32;

Future<void> _start(WidgetTester tester, String key) async {
  await tester.pumpWidget(const MobileApp());
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextField).first, _address);
  await tester.enterText(find.byType(TextField).last, key);
  await tester.pumpAndSettle();
}

void _expectForm(WidgetTester tester, String address, String key) {
  expect(find.text('连接服务器'), findsOneWidget);
  final fields = tester.widgetList<TextField>(find.byType(TextField));
  expect(fields.map((field) => field.controller!.text), [address, key]);
  expect(fields.last.obscureText, isTrue);
  expect(find.byTooltip('显示密钥'), findsOneWidget);
  expect(
    tester.widget<FilledButton>(find.byType(FilledButton)).enabled,
    isTrue,
  );
}

Future<void> _tap(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<void> _switchApps(
  WidgetTester tester, {
  bool restart = false,
  bool loseInput = false,
}) async {
  final change = tester.binding.handleAppLifecycleStateChanged;
  change(AppLifecycleState.inactive);
  if (loseInput) {
    // Simulate input being lost after focus moves to another app.
    for (final field in tester.widgetList<TextField>(find.byType(TextField))) {
      field.controller!.clear();
    }
  }
  change(AppLifecycleState.hidden);
  change(AppLifecycleState.paused);
  await tester.pump(const Duration(seconds: 1));
  if (restart) {
    // Paused apps normally stop drawing. Dispose the old tree before resume.
    tester.binding.scheduleForcedFrame();
    await tester.pumpWidget(const SizedBox.shrink());
    expect(find.byType(Login), findsNothing);
  }
  change(AppLifecycleState.hidden);
  change(AppLifecycleState.inactive);
  change(AppLifecycleState.resumed);
  if (restart) await tester.pumpWidget(const MobileApp());
  await tester.pumpAndSettle();
  expect(await const FlutterSecureStorage().readAll(), isEmpty);
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  testWidgets('iPhone 仅可对当前 HTTPS 地址临时忽略证书，切换地址或恢复草稿时重置', (tester) async {
    await _start(tester, _key);
    SwitchListTile option() => tester.widget(find.byType(SwitchListTile));
    final toggle = find.text('忽略 HTTPS 证书验证');
    expect(option().value, isFalse);
    await _tap(tester, toggle);
    expect(option().value, isTrue);
    expect(find.textContaining('中间人攻击'), findsOneWidget);
    final address = find.byType(TextField).first;
    await tester.enterText(address, 'https://ops.example.test:9443/api');
    await tester.pumpAndSettle();
    expect(option().value, isFalse);
    await _tap(tester, toggle);
    await tester.enterText(address, 'http://localhost:8010');
    await tester.pumpAndSettle();
    expect(option().value, isFalse);
    expect(option().onChanged, isNull);
    await tester.enterText(address, _address);
    await tester.pumpAndSettle();
    await _tap(tester, toggle);
    await _switchApps(tester, restart: true);
    _expectForm(tester, _address, _key);
    expect(option().value, isFalse);
    await _tap(tester, toggle);
    await _tap(tester, find.text('体验离线演示'));
    await _tap(tester, find.byTooltip('断开连接'));
    expect(option().value, isFalse);
    await _tap(tester, toggle);
    await _tap(tester, find.text('清空'));
    expect(option().value, isFalse);
    expect(option().onChanged, isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('切换应用后保留地址与未完成的密钥，重新遮挡且可继续输入', (tester) async {
    await _start(tester, _partial);
    await _tap(tester, find.byTooltip('显示密钥'));
    expect(find.byTooltip('隐藏密钥'), findsOneWidget);
    await _switchApps(tester);
    _expectForm(tester, _address, _partial);
    await tester.enterText(find.byType(TextField).last, _key);
    await _switchApps(tester, loseInput: true);
    _expectForm(tester, _address, _key);
  });

  testWidgets('退出离线演示后保留登录草稿', (tester) async {
    await _start(tester, _key);
    await _tap(tester, find.text('体验离线演示'));
    await _tap(tester, find.byTooltip('断开连接'));
    _expectForm(tester, _address, _key);
  });

  testWidgets('密钥校验失败后，切到其他应用再返回仍可修改', (tester) async {
    await _start(tester, _partial);
    await _tap(tester, find.text('连接'));
    expect(find.textContaining('连接密钥必须是'), findsOneWidget);
    await _switchApps(tester);
    _expectForm(tester, _address, _partial);
  });

  testWidgets('后台回收后恢复草稿且不自动连接，主动清空后不再恢复', (tester) async {
    await _start(tester, _key);
    await _switchApps(tester, restart: true);
    _expectForm(tester, _address, _key);
    await _tap(tester, find.text('清空'));
    _expectForm(tester, '', '');
    await _switchApps(tester, restart: true);
    _expectForm(tester, '', '');
  });
}
