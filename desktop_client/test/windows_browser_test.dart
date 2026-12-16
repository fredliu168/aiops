import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/windows_browser.dart';

const _prefix = 'com.pichillilorenzo/';
const _environment = '${_prefix}flutter_webview_environment';
const _manager = '${_prefix}flutter_inappwebview_manager';

void main() {
  final platform = TargetPlatformVariant.only(TargetPlatform.windows);
  testWidgets('缺少 WebView2 Runtime 时不创建网页或降级成系统浏览器', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel(_environment),
      (call) async {
        expect(call.method, 'getAvailableVersion');
        return null;
      },
    );
    await expectLater(
      WindowsBrowser.open(
        port: 54120,
        realm: 'test',
        password: 'test',
        receive: (_) async {},
      ),
      throwsA(isA<WebViewRuntimeMissing>()),
    );
  }, variant: platform);

  testWidgets('WebView2 隔离环境、代理认证、页面导航、鼠标事件与原生弹窗', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final pages = <Map>[];
    final commands = <int, List<MethodCall>>{};
    final events = <MethodCall>[];
    final disposed = <int>[];
    late Map env;
    bool closed = false;

    void mock(String name, Future<dynamic> Function(MethodCall) handler) =>
        messenger.setMockMethodCallHandler(MethodChannel(name), handler);

    mock(_environment, (call) async {
      if (call.method == 'getAvailableVersion') return '136.0.0.0';
      expect(call.method, 'create');
      env = call.arguments as Map;
      mock('${_environment}_${env['id']}', (call) async {
        closed = call.method == 'dispose';
        return null;
      });
      return null;
    });
    mock(_manager, (call) async {
      if (call.method == 'dispose') {
        disposed.add(call.arguments['id']);
        return null;
      }
      expect(call.method, 'createInAppWebView');
      pages.add(call.arguments);
      final id = pages.length;
      commands[id] = [];
      for (final channel in [
        'custom_platform_view_${id}_events',
        'custom_platform_view_$id',
        'flutter_inappwebview_$id',
      ]) {
        mock('$_prefix$channel', (call) async {
          commands[id]!.add(call);
          return switch (call.method) {
            'canGoBack' => true,
            'canGoForward' => false,
            'evaluateJavascript' => '"selected text"',
            _ => null,
          };
        });
      }
      return id;
    });
    final browser = (await tester.runAsync(
      () => WindowsBrowser.open(
        port: 54120,
        realm: 'Xingxun-test',
        password: 'test-password',
        receive: (call) async {
          events.add(call);
        },
      ),
    ))!;
    final settings = env['settings'] as Map;
    final args = settings['additionalBrowserArguments'] as String;
    expect(args, contains('--proxy-server=http://127.0.0.1:54120'));
    expect(args, contains('--proxy-bypass-list=<-loopback>'));
    expect(args, isNot(contains('test-password')));
    final folder = Directory(settings['userDataFolder']);
    expect(folder.existsSync(), isTrue);

    Future<dynamic> native(String method, Map args) async {
      const channel = MethodChannel('${_prefix}flutter_inappwebview_1');
      dynamic response;
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, args)),
        (data) {
          if (data != null) response = channel.codec.decodeEnvelope(data);
        },
      );
      await tester.pump();
      return response;
    }

    Future<void> show(int id) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(builder: (context) => browser.viewport(context, id)),
        ),
      );
      await tester.pump();
    }

    const url = 'https://example.invalid/';
    await browser.send('load', 0, url: 'http://localhost/old');
    await browser.send('load', 0, url: url);
    await show(0);
    expect(pages.single['webViewEnvironmentId'], env['id']);
    expect(pages.single['initialSettings']['incognito'], isTrue);
    expect(pages.single['initialUrlRequest'], isNull);
    final first = commands[1]!;
    expect(
      first
          .where((c) => c.method == 'loadUrl')
          .single
          .arguments['urlRequest']['url'],
      url,
    );

    Future<dynamic> auth(String host, int port, String realm) =>
        native('onReceivedHttpAuthRequest', {
          'protectionSpace': {
            'host': host,
            'protocol': 'http',
            'port': port,
            'realm': realm,
          },
          'previousFailureCount': 1,
        });
    final credentials = await auth('127.0.0.1', 54120, 'Xingxun-test');
    expect(credentials['username'], 'browser');
    expect(credentials['password'], 'test-password');
    expect(await auth('example.invalid', 54120, 'Xingxun-test'), isNull);
    expect(await auth('127.0.0.1', 54121, 'Xingxun-test'), isNull);
    expect(await auth('127.0.0.1', 54120, 'website'), isNull);

    await native('onLoadStart', {'url': url});
    await native('onTitleChanged', {'title': 'Docs'});
    await native('onLoadStop', {'url': url});
    expect(events.last.arguments['title'], 'Docs');
    expect(events.last.arguments['back'], isTrue);
    expect(events.last.arguments['loading'], isFalse);
    await native('onLoadStart', {'url': url});
    await native('onProgressChanged', {'progress': 100});
    await native('onReceivedHttpError', {
      'request': {'isForMainFrame': true, 'url': url},
      'errorResponse': {'statusCode': 502},
    });
    expect(events.last.arguments['error'], 'HTTP 502');
    expect(events.last.arguments['loading'], isFalse);
    await native('onLoadStart', {'url': url});
    await native('onLoadStop', {'url': url});
    expect(events.last.arguments['error'], isNull);
    for (final method in ['back', 'forward', 'reload', 'stop']) {
      await browser.send(method, 0);
    }
    expect(
      first.map((e) => e.method),
      containsAll(['goBack', 'goForward', 'reload', 'stopLoading']),
    );

    final point = tester.getCenter(find.byType(Texture));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: point);
    await mouse.down(point);
    await mouse.up();
    await tester.sendEventToBinding(
      PointerScrollEvent(position: point, scrollDelta: const Offset(0, 100)),
    );
    await tester.pump(const Duration(milliseconds: 120));
    expect(
      first.map((e) => e.method),
      containsAll(['setPointerButton', 'setScrollDelta']),
    );
    expect(events.last.arguments['selected'], isTrue);
    await mouse.removePointer();

    expect(
      await native('onCreateWindow', {
        'windowId': 45,
        'isForMainFrame': true,
        'request': {'url': url},
      }),
      isTrue,
    );
    final popup = events.last.arguments['tabId'] as int;
    expect(popup, isNegative);
    await show(popup);
    expect(pages.last['windowId'], 45);
    expect(pages.last['webViewEnvironmentId'], env['id']);
    expect(commands[2]!.where((e) => e.method == 'loadUrl'), isEmpty);
    await show(0);
    expect(pages, hasLength(2));
    expect(find.byType(Texture), findsOneWidget);
    await browser.send('closeTab', popup);
    await show(0);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(disposed, [2]);
    await browser.send('home', 0);
    await show(0);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(disposed, [2, 1]);
    await tester.runAsync(browser.close);
    expect(closed, isTrue);
    expect(folder.existsSync(), isFalse);
    expect(tester.takeException(), isNull);
  }, variant: platform);
}
