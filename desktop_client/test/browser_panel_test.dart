import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

const secret =
    '1717171717171717171717171717171717171717171717171717171717171717';
const session =
    '2323232323232323232323232323232323232323232323232323232323232323';

class ProxyApi extends ServerApi {
  ProxyApi(int port, {this.batch = false})
    : super(
        ServerProfile(
          id: 'proxy',
          name: 'proxy',
          origin: 'http://127.0.0.1:$port',
        ),
        secret,
      );
  final bool batch;
  final calls = <Map<String, Object?>>[];
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    if (operation['op'] == 'browserproxytickets') {
      if (!batch) throw StateError('请求格式无效');
      calls.add(operation);
      return {
        'sessions': [
          for (var i = 0; i < 15; i++) i.toRadixString(16).padLeft(64, '0'),
          session,
        ],
        'ttl_seconds': 30,
        'protocol': 'tcp.aesgcm.v2',
      };
    }
    calls.add(operation);
    return {'session': session};
  }
}

class Reader {
  Reader(Socket socket) : iterator = StreamIterator(socket);
  final StreamIterator<Uint8List> iterator;
  final pending = <int>[];
  Future<List<int>> read(int count) async {
    while (pending.length < count) {
      if (!await iterator.moveNext()) throw StateError('EOF');
      pending.addAll(iterator.current);
    }
    final result = pending.sublist(0, count);
    pending.removeRange(0, count);
    return result;
  }
}

Future<void> authenticate(Socket socket, Reader reader, String password) async {
  socket.add([5, 1, 2]);
  expect(await reader.read(2), [5, 2]);
  socket.add([
    1,
    7,
    ...utf8.encode('browser'),
    password.length,
    ...utf8.encode(password),
  ]);
}

void main() {
  for (final batch in [false, true]) {
    test('本地 SOCKS 使用认证、远端 DNS 和逐帧加密通道 batch=$batch', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final api = ProxyApi(server.port, batch: batch);
      final proxy = BrowserProxyServer(api);
      await proxy.start();
      addTearDown(() async {
        await proxy.close();
        api.close();
        await server.close(force: true);
      });
      final done = Completer<void>();
      server.listen((request) async {
        try {
          expect(request.uri.path, '/v1/browser-proxy');
          expect(request.uri.queryParameters['s'], session);
          expect(
            request.headers.value('Origin'),
            'http://127.0.0.1:${server.port}',
          );
          final ws = await WebSocketTransformer.upgrade(
            request,
            protocolSelector: (_) => batch ? 'tcp.aesgcm.v2' : 'tcp.aesgcm.v1',
          );
          final aes = AesGcm.with256bits();
          Future<SecretKey> derive(String direction) =>
              Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
                secretKey: SecretKey(List.filled(32, 23)),
                nonce: List.filled(32, 35),
                info: utf8.encode('api-ssh/v1/proxy/$direction'),
              );
          final incoming = await derive('c2s'), outgoing = await derive('s2c');
          var seq = 0;
          Future<void> send(List<int> data) async {
            final nonce = (ByteData(
              12,
            )..setUint64(4, seq++)).buffer.asUint8List();
            final box = await aes.encrypt(
              data,
              secretKey: outgoing,
              nonce: nonce,
            );
            ws.add([...nonce, ...box.cipherText, ...box.mac.bytes]);
          }

          final frames = StreamIterator<dynamic>(ws);
          if (batch) {
            expect(await frames.moveNext(), isTrue);
            final hello = List<int>.from(frames.current as List);
            final target = await aes.decrypt(
              SecretBox(
                hello.sublist(12, hello.length - 16),
                nonce: hello.sublist(0, 12),
                mac: Mac(hello.sublist(hello.length - 16)),
              ),
              secretKey: incoming,
            );
            expect(jsonDecode(utf8.decode(target)), {
              'host': 'server-dns.example',
              'port': 443,
            });
            expect(
              ByteData.sublistView(Uint8List.fromList(hello)).getUint64(4),
              0,
            );
          }
          await send(utf8.encode('OK'));
          expect(await frames.moveNext(), isTrue);
          final frame = List<int>.from(frames.current as List);
          expect(
            ByteData.sublistView(Uint8List.fromList(frame)).getUint64(4),
            batch ? 1 : 0,
          );
          final plain = await aes.decrypt(
            SecretBox(
              frame.sublist(12, frame.length - 16),
              nonce: frame.sublist(0, 12),
              mac: Mac(frame.sublist(frame.length - 16)),
            ),
            secretKey: incoming,
          );
          expect(utf8.decode(plain), 'hello from local WebKit');
          await send(plain);
          done.complete();
        } catch (e, s) {
          done.completeError(e, s);
        }
      });
      final socket = await Socket.connect('127.0.0.1', proxy.port);
      addTearDown(socket.destroy);
      final reader = Reader(socket);
      await authenticate(socket, reader, proxy.password);
      expect(await reader.read(2), [1, 0]);
      const host = 'server-dns.example';
      socket.add([5, 1, 0, 3, host.length, ...utf8.encode(host), 1, 187]);
      expect((await reader.read(10))[1], 0);
      const text = 'hello from local WebKit';
      socket.add(utf8.encode(text));
      expect(utf8.decode(await reader.read(text.length)), text);
      await done.future;
      expect(
        api.calls.single,
        batch
            ? {'op': 'browserproxytickets', 'count': 16}
            : {'op': 'browserproxy', 'host': host, 'port': 443},
      );
    });
  }
  test('本机端口冲突时拒绝 localhost 映射，不访问占用端口的服务', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final api = ProxyApi(1);
    final proxy = BrowserProxyServer(api);
    addTearDown(() async {
      await proxy.close();
      api.close();
      await listener.close();
    });
    await expectLater(
      proxy.ensureLoopback('127.0.0.1', listener.port),
      throwsStateError,
    );
    expect(api.calls, isEmpty);
  });
  test('同服务器多窗体共享 localhost 映射，最后关闭时释放端口', () async {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final api1 = ProxyApi(1), api2 = ProxyApi(1), otherApi = ProxyApi(2);
    final first = BrowserProxyServer(api1),
        second = BrowserProxyServer(api2),
        other = BrowserProxyServer(otherApi);
    addTearDown(() async {
      await first.close();
      await second.close();
      await other.close();
      api1.close();
      api2.close();
      otherApi.close();
    });
    await first.ensureLoopback('127.0.0.1', port);
    await second.ensureLoopback('localhost', port);
    await expectLater(
      other.ensureLoopback('127.0.0.1', port),
      throwsStateError,
    );
    await first.close();
    await expectLater(
      ServerSocket.bind(InternetAddress.loopbackIPv4, port),
      throwsA(isA<SocketException>()),
    );
    await second.close();
    final released = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      port,
    );
    await released.close();
  });

  test('浏览器取消本地预连接不会误报服务器故障', () async {
    final api = ProxyApi(1);
    final errors = <String>[];
    final proxy = BrowserProxyServer(api, onError: errors.add);
    await proxy.start();
    addTearDown(() async {
      await proxy.close();
      api.close();
    });
    final socket = await Socket.connect('127.0.0.1', proxy.port);
    final reader = Reader(socket);
    await authenticate(socket, reader, proxy.password);
    // Leave the auth reply unread, then abort as WebKit does on navigation.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    socket.destroy();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(errors, isEmpty);
    expect(api.calls, isEmpty);
  });

  test('无认证或错误凭据不能借用服务器出口', () async {
    final api = ProxyApi(1), proxy = BrowserProxyServer(ProxyApi(1));
    await proxy.start();
    addTearDown(() async {
      await proxy.close();
      api.close();
      proxy.api.close();
    });
    final socket = await Socket.connect('127.0.0.1', proxy.port);
    addTearDown(socket.destroy);
    final reader = Reader(socket);
    await authenticate(socket, reader, 'wrong');
    expect(await reader.read(2), [1, 1]);
    expect((proxy.api as ProxyApi).calls, isEmpty);
  });
}
