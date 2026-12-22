import 'dart:convert';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_chrome_test.dart' show DesktopApi;
import 'support/desktop.dart';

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
  testWidgets('网页下载跨标签显示，区分未知大小、保存完成和失败', (tester) async {
    await _open(tester, size: const Size(420, 320));
    Future<void> progress(String id, int bytes, int total, String state) =>
        _native(tester, 'download', 999, {
          'id': id,
          'name': 'archive.zip',
          'received': bytes,
          'total': total,
          'state': state,
        });
    await progress('a', 256, 1024, 'running');
    expect(find.textContaining('25%'), findsOneWidget);
    await progress('a', 512, 1024, 'running');
    expect(find.textContaining('50%'), findsOneWidget);
    await tester.tap(_add);
    await tester.pump();
    await progress('b', 128, -1, 'running');
    expect(find.text('archive.zip'), findsNWidgets(2));
    expect(find.textContaining('128 B'), findsOneWidget);
    expect(find.textContaining('50%'), findsOneWidget);
    await progress('a', 1024, 1024, 'done');
    await progress('b', 128, -1, 'failed');
    expect(find.textContaining('已保存'), findsOneWidget);
    expect(find.text('下载失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 7));
    expect(find.byKey(const Key('browser-downloads')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  final platforms = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });

  for (final desktop in [true, false]) {
    testWidgets('Windows 连接后从${desktop ? 'Dock' : '侧栏'}打开浏览器', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const profile = ServerProfile(
        id: 'test',
        name: '测试服务器',
        origin: 'http://localhost',
        rememberSecret: true,
      );
      SharedPreferences.setMockInitialValues({
        'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
        'ui.desktop': desktop,
      });
      FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
      await tester.pumpWidget(
        XingxunDesktopApp(createApi: (server, _) => DesktopApi(server)),
      );
      await tester.pumpAndSettle();
      final entry = desktop
          ? find.byKey(const Key('dock-browser'))
          : find.text('浏览器');
      if (desktop) {
        final icon = find.descendant(
          of: entry,
          matching: find.byType(IconButton),
        );
        expect(tester.widget<IconButton>(icon).onPressed, isNull);
        await openServersFromDesktop(tester);
      } else {
        final button = find.ancestor(
          of: entry,
          matching: find.byWidgetPredicate((w) => w is TextButton),
        );
        expect(tester.widget<TextButton>(button).onPressed, isNull);
      }
      await _tap(tester, find.text(profile.name).hitTestable());
      await tester.tap(entry);
      await tester.pump();
      await tester.pump();
      expect(find.byType(BrowserPanel), findsOneWidget);
      expect(find.byType(BrowserStartPage), findsOneWidget);
      expect(_address, findsOneWidget);
      expect(_tab(0), findsOneWidget);
      expect(find.textContaining('当前支持 macOS'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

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
  }, variant: platforms);

  testWidgets('网页新开子标签不重复加载，关闭后丢弃迟到的事件', (tester) async {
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
  }, variant: platforms);

  testWidgets('地址栏支持平台对应的新建、关闭、全选地址和正反向切换快捷键', (tester) async {
    await _open(tester);
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    if (windows) {
      final status = find.descendant(
        of: find.byKey(const Key('browser-status-bar')),
        matching: find.byType(Text),
      );
      final shortcuts = tester.widget<Text>(status).data!;
      expect(shortcuts, matches(RegExp(r'Ctrl\+T\b')));
      expect(shortcuts, contains('Ctrl+W'));
      expect(shortcuts, contains('Ctrl+Tab'));
      expect(shortcuts, isNot(contains('⌘')));
    }
    Future<void> press(LogicalKeyboardKey key, {bool shift = false}) async {
      final modifier = windows || key == LogicalKeyboardKey.tab
          ? LogicalKeyboardKey.controlLeft
          : LogicalKeyboardKey.metaLeft;
      await tester.sendKeyDownEvent(modifier);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(key);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
    }

    await tester.enterText(_address, 'first');
    await press(LogicalKeyboardKey.keyL);
    expect(_controller(tester).selection.textInside('first'), 'first');
    await press(LogicalKeyboardKey.keyT);
    expect(_tab(1), findsOneWidget);
    await tester.enterText(_address, 'second');
    await press(LogicalKeyboardKey.keyT);
    await tester.enterText(_address, 'third');
    await press(LogicalKeyboardKey.tab, shift: true);
    expect(_controller(tester).text, 'second');
    await press(LogicalKeyboardKey.tab);
    expect(_controller(tester).text, 'third');
    await press(LogicalKeyboardKey.tab);
    expect(_controller(tester).text, 'first');
    await _tap(tester, _address);
    await press(LogicalKeyboardKey.keyW);
    expect(_tab(0), findsNothing);
    expect(_controller(tester).text, 'second');
  }, variant: platforms);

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
  }, variant: platforms);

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
  }, variant: platforms);
}
