import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart' as ssh;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'browser_panel_test.dart' show Reader, authenticate;

class _EchoChannel implements ssh.SSHSocket {
  final _data = StreamController<List<int>>();

  @override
  Stream<Uint8List> get stream => _data.stream.map(Uint8List.fromList);
  @override
  StreamSink<List<int>> get sink => _data.sink;
  @override
  Future<void> flush() =>
      throw StateError('Do not flush the shared SSH transport');
  @override
  Future<void> get done => _data.done;
  @override
  Future<void> close() => _data.close();
  @override
  void destroy() => unawaited(close());
}

class _SshApi extends ServerApi implements SshBrowserTransport {
  _SshApi()
    : super(
        const ServerProfile(
          id: 'ssh',
          name: 'SSH',
          origin: 'ssh://alice@host.test:22',
        ),
        '00' * 32,
      );

  final targets = <(String, int)>[];
  final channels = <_EchoChannel>[];
  bool denied = false;
  int apiCalls = 0;

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    apiCalls++;
    throw StateError('Unexpected ticket or workspace request');
  }

  @override
  Future<ssh.SSHSocket> openBrowserChannel(String host, int port) async {
    targets.add((host, port));
    if (denied) throw ssh.SSHChannelOpenError(1, 'Administratively prohibited');
    final channel = _EchoChannel();
    channels.add(channel);
    return channel;
  }
}

Future<Socket> _connect(int port) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  addTearDown(socket.destroy);
  return socket;
}

String _auth(BrowserProxyServer proxy) =>
    'Proxy-Authorization: Basic ${base64Encode(ascii.encode('browser:${proxy.password}'))}\r\n';

void main() {
  late _SshApi api;
  late BrowserProxyServer proxy;
  late List<String> errors;

  setUp(() {
    api = _SshApi();
    errors = [];
    proxy = BrowserProxyServer(api, onError: errors.add);
  });

  tearDown(() async {
    await proxy.close();
    expect(api.apiCalls, 0);
    api.close();
  });

  testWidgets('SSH 开始页标明当前出口和回环地址的含义', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BrowserPanel.withChannel(
            api: api,
            channel: const MethodChannel('test/browser-ssh'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('SSH · host.test:22'), findsOneWidget);
    expect(find.textContaining('127.0.0.1 指向远端服务器'), findsOneWidget);
    expect(api.targets, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  test('SSH 浏览器通过 SOCKS 交给远端解析主机名，关闭时释放通道', () async {
    await proxy.start();
    await BrowserProxyTickets.forApi(api).warm();
    final socket = await _connect(proxy.port);
    final reader = Reader(socket);
    await authenticate(socket, reader, proxy.password);
    expect(await reader.read(2), [1, 0]);
    const name = 'internal.example';
    final payload = [0x16, 3, 1, 0, 0xff];
    socket.add([
      5,
      1,
      0,
      3,
      name.length,
      ...ascii.encode(name),
      1,
      187,
      ...payload,
    ]);
    expect((await reader.read(10))[1], 0);
    expect(await reader.read(payload.length), payload);
    expect(api.targets, [(name, 443)]);
    await proxy.close();
    await api.channels.single.done.timeout(const Duration(seconds: 2));
    expect(errors, isEmpty);
  });

  test('HTTP 代理验证本机凭据，SSH 通道只收到首个请求及正文', () async {
    await proxy.start(http: true);
    final rejected = await _connect(proxy.port);
    rejected.write('GET http://host.test/ HTTP/1.1\r\n\r\n');
    expect(
      await ascii.decoder.bind(rejected).join(),
      startsWith('HTTP/1.1 407'),
    );
    expect(api.targets, isEmpty);

    final socket = await _connect(proxy.port);
    socket.write(
      'POST http://app:8080/login HTTP/1.1\r\n${_auth(proxy)}'
      'Content-Length: 3\r\n\r\nabcGET http://other/ HTTP/1.1\r\n\r\n',
    );
    const head =
        'POST /login HTTP/1.1\r\nHost: app:8080\r\nConnection: close\r\n'
        'Content-Length: 3\r\n\r\nabc';
    expect(ascii.decode(await Reader(socket).read(head.length)), head);
    expect(api.targets, [('app', 8080)]);
    expect(errors, isEmpty);
  });

  test('HTTPS 仅在 SSH 通道建立后应答，拒绝转发时返回 502', () async {
    await proxy.start(http: true);
    final request = 'CONNECT [::1]:443 HTTP/1.1\r\n${_auth(proxy)}\r\n';
    api.denied = true;
    final rejected = await _connect(proxy.port);
    rejected.write(request);
    expect(
      await ascii.decoder.bind(rejected).join(),
      startsWith('HTTP/1.1 502'),
    );
    expect(errors.single, contains('SSH 服务器拒绝端口转发'));
    expect(api.channels, isEmpty);

    api.denied = false;
    final socket = await _connect(proxy.port);
    final reader = Reader(socket);
    final bytes = [0x16, 3, 1, 0, 0xff];
    socket.add([...ascii.encode(request), ...bytes]);
    const ready = 'HTTP/1.1 200 Connection Established\r\n\r\n';
    expect(ascii.decode(await reader.read(ready.length)), ready);
    expect(await reader.read(bytes.length), bytes);
    expect(api.targets, [('::1', 443), ('::1', 443)]);
    socket.destroy();
    await api.channels.single.done.timeout(const Duration(seconds: 2));
  });

  test('WebKit 回环映射只在同一 SSH 会话的多个窗口间共享', () async {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final otherApi = _SshApi();
    final second = BrowserProxyServer(api);
    final other = BrowserProxyServer(otherApi);
    addTearDown(() async {
      await second.close();
      await other.close();
      otherApi.close();
    });

    await proxy.ensureLoopback('127.0.0.1', port);
    await second.ensureLoopback('localhost', port);
    await expectLater(
      other.ensureLoopback('localhost', port),
      throwsStateError,
    );
    await proxy.close();
    final socket = await _connect(port);
    socket.add([7, 8, 9]);
    expect(await Reader(socket).read(3), [7, 8, 9]);
    expect(api.targets, [('127.0.0.1', port)]);
    await second.close();
    await other.ensureLoopback('localhost', port);
    expect(otherApi.targets, isEmpty);
  });
}
