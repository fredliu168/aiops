import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

const _channel = MethodChannel('test/browser-tabs');
const _url = 'https://example.invalid/docs';
final _address = find.byKey(const Key('browser-address'));
final _add = find.byKey(const Key('browser-new-tab'));
Finder _tab(int id) => find.byKey(Key('browser-tab-$id'));
Finder _close(int id) => find.byKey(Key('browser-close-tab-$id'));

class _BrowserApi extends ServerApi {
  _BrowserApi()
    : super(
        const ServerProfile(
          id: 'test',
          name: 'Test',
          origin: 'https://example.invalid',
        ),
        '00' * 32,
      );

  @override
  Future<dynamic> call(Map<String, Object?> operation, {String prefix = ''}) =>
      throw StateError('模拟浏览器不应请求服务器');
}

Future<List<MethodCall>> _open(
  WidgetTester tester, {
  Size size = const Size(980, 620),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final api = _BrowserApi();
  addTearDown(api.close);
  final calls = <MethodCall>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, (call) async {
    calls.add(call);
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: BrowserPanel.withChannel(api: api, channel: _channel),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return calls;
}

Future<void> _native(
  WidgetTester tester,
  String method,
  int id, [
  Map<String, Object?> data = const {},
]) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _channel.name,
    _channel.codec.encodeMethodCall(MethodCall(method, {'tabId': id, ...data})),
    (_) {},
  );
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _visit(WidgetTester tester) async {
  await tester.enterText(_address, _url);
  await tester.testTextInput.receiveAction(TextInputAction.go);
  await tester.pump();
  await _native(tester, 'event', 0, {
    'url': _url,
    'title': 'Docs',
    'loading': false,
  });
  await tester.pumpAndSettle();
}

TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_address).controller!;

void main() {
  final mac = TargetPlatformVariant.only(TargetPlatform.macOS);

  testWidgets('切换标签保留地址草稿和页面历史，后台更新不会接管当前页', (tester) async {
    final calls = await _open(tester);
    await _visit(tester);
    await _tap(tester, _add);
    expect(_controller(tester).text, isEmpty);
    await tester.enterText(_address, '未提交的搜索');
    await _native(tester, 'event', 0, {
      'url': _url,
      'title': 'Guide',
      'loading': false,
      'back': true,
    });
    expect(_controller(tester).text, '未提交的搜索');
    expect(
      find.descendant(of: _tab(0), matching: find.text('Guide')),
      findsOneWidget,
    );
    await _tap(tester, _tab(0));
    expect(_controller(tester).text, _url);
    await _tap(tester, find.byTooltip('后退'));
    expect(calls.last.method, 'back');
    expect(calls.last.arguments['tabId'], 0);
    await _tap(tester, _tab(1));
    expect(_controller(tester).text, '未提交的搜索');
    await _tap(tester, _close(0));
    expect(_controller(tester).text, '未提交的搜索');
    final load = calls.where((call) => call.method == 'load').single;
    expect(load.arguments, {'tabId': 0, 'url': _url});
    await _tap(tester, _close(1));
    expect(_tab(2), findsOneWidget);
    expect(_controller(tester).text, isEmpty);
    expect(find.byType(BrowserStartPage), findsOneWidget);
  }, variant: mac);

  testWidgets('WebKit 新开子标签不重复加载，关闭后丢弃迟到的事件', (tester) async {
    final calls = await _open(tester);
    await _visit(tester);
    calls.clear();
    const child = 'https://example.invalid/child';
    await _native(tester, 'newTab', -1, {'sourceId': 0, 'url': child});
    await _native(tester, 'event', -1, {
      'title': 'Child',
      'url': child,
      'loading': false,
    });
    await tester.pumpAndSettle();
    expect(_controller(tester).text, child);
    expect(calls.where((call) => call.method == 'load'), isEmpty);
    expect(
      calls.lastWhere((call) => call.method == 'selectTab').arguments['tabId'],
      -1,
    );
    await _native(tester, 'shortcut', -1, {'action': 'new'});
    await tester.pumpAndSettle();
    expect(_tab(1), findsOneWidget);
    await _tap(tester, _tab(-1));
    await _native(tester, 'closeTab', -1);
    await _native(tester, 'event', -1, {
      'title': 'Late',
      'url': child,
      'loading': false,
    });
    await tester.pumpAndSettle();
    expect(_tab(-1), findsNothing);
    expect(find.text('Late'), findsNothing);
    expect(_controller(tester).text, isEmpty);
    expect(
      calls
          .where((call) => call.method == 'closeTab')
          .single
          .arguments['tabId'],
      -1,
    );
  }, variant: mac);

  testWidgets('地址栏支持 ⌘T、⌘W、⌘L 和 Ctrl+Tab', (tester) async {
    await _open(tester);
    Future<void> press(LogicalKeyboardKey key, {bool ctrl = false}) async {
      final modifier = ctrl
          ? LogicalKeyboardKey.controlLeft
          : LogicalKeyboardKey.metaLeft;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
    }

    await tester.enterText(_address, 'first');
    await press(LogicalKeyboardKey.keyL);
    expect(_controller(tester).selection.textInside('first'), 'first');
    await press(LogicalKeyboardKey.keyT);
    expect(_tab(1), findsOneWidget);
    await tester.enterText(_address, 'second');
    await press(LogicalKeyboardKey.tab, ctrl: true);
    expect(_controller(tester).text, 'first');
    await _tap(tester, _address);
    await press(LogicalKeyboardKey.keyW);
    expect(_tab(0), findsNothing);
    expect(_controller(tester).text, 'second');
  }, variant: mac);

  testWidgets('窄窗口打开多个标签后，新建与当前标签的关闭按钮仍可见', (tester) async {
    await _open(tester, size: const Size(420, 300));
    for (var i = 0; i < 8; i++) {
      await _tap(tester, _add);
    }
    expect(_add.hitTestable(), findsOneWidget);
    expect(_close(8).hitTestable(), findsOneWidget);
    await _tap(tester, _close(8));
    expect(_tab(7).hitTestable(), findsOneWidget);
    await _tap(tester, find.byKey(const Key('browser-all-tabs')));
    final first = find.byKey(const Key('browser-menu-tab-0'));
    await tester.ensureVisible(first);
    await tester.pumpAndSettle();
    await _tap(tester, first);
    expect(_tab(0).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: mac);

  testWidgets('开始页搜索词独立保留，回到首页时忽略旧页面的回调', (tester) async {
    final calls = await _open(tester);
    final query = find.descendant(
      of: find.byType(BrowserStartPage),
      matching: find.byType(TextField),
    );
    await tester.enterText(query, '使用指南');
    await _tap(tester, _add);
    expect(tester.widget<TextField>(query).controller!.text, isEmpty);
    await _tap(tester, _tab(0));
    expect(tester.widget<TextField>(query).controller!.text, '使用指南');
    await _visit(tester);
    await _tap(tester, find.byTooltip('开始页'));
    expect(calls.last.method, 'home');
    await _native(tester, 'event', 0, {'title': 'Old', 'url': _url});
    expect(_controller(tester).text, isEmpty);
    expect(find.text('Old'), findsNothing);
    expect(query, findsOneWidget);
  }, variant: mac);
}
