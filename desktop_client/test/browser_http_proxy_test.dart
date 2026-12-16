import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

import 'browser_panel_test.dart' show ProxyApi, Reader, session;

String _auth(BrowserProxyServer proxy) =>
    'Proxy-Authorization: Basic ${base64Encode(ascii.encode('browser:${proxy.password}'))}\r\n';

Future<BrowserProxyServer> _start(ProxyApi api) async {
  final proxy = BrowserProxyServer(api);
  await proxy.start(http: true);
  addTearDown(() async {
    await proxy.close();
    api.close();
  });
  return proxy;
}

Future<String> _reject(BrowserProxyServer proxy, String request) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, proxy.port);
  addTearDown(socket.destroy);
  socket.add(ascii.encode(request));
  return ascii.decoder.bind(socket).join().timeout(const Duration(seconds: 5));
}

/// Check the actual destination and every byte received by the remote end.
/// The mock never connects to the requested address.
Future<void> _exchange({
  required String host,
  required int port,
  required String request,
  required String forwarded,
  bool connect = false,
  bool batch = true,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  final api = ProxyApi(server.port, batch: batch);
  final proxy = await _start(api);
  const response =
      'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nOK';
  final expectedReply = connect ? 'remote TLS bytes' : response;
  final received = Completer<String>();
  server.listen((r) async {
    try {
      expect(r.uri.path, '/v1/browser-proxy');
      expect(r.uri.queryParameters['s'], session);
      final ws = await WebSocketTransformer.upgrade(
        r,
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
      Future<void> send(String message) async {
        final nonce = (ByteData(12)..setUint64(4, seq++)).buffer.asUint8List();
        final box = await aes.encrypt(
          ascii.encode(message),
          secretKey: outgoing,
          nonce: nonce,
        );
        ws.add(box.concatenation());
      }

      final frames = StreamIterator<dynamic>(ws);
      Future<String> decode() async {
        final box = SecretBox.fromConcatenation(
          frames.current as List<int>,
          nonceLength: 12,
          macLength: 16,
        );
        return latin1.decode(await aes.decrypt(box, secretKey: incoming));
      }

      if (batch) {
        expect(await frames.moveNext(), isTrue);
        expect(jsonDecode(await decode()), {'host': host, 'port': port});
      } else {
        expect(api.calls.single, {
          'op': 'browserproxy',
          'host': host,
          'port': port,
        });
      }
      await send('OK');
      final stream = StringBuffer();
      var replied = false;
      while (await frames.moveNext()) {
        stream.write(await decode());
        if (!replied && stream.length >= forwarded.length) {
          await send(expectedReply);
          replied = true;
        }
      }
      received.complete(stream.toString());
    } catch (e, s) {
      received.completeError(e, s);
    }
  });

  final socket = await Socket.connect(InternetAddress.loopbackIPv4, proxy.port);
  addTearDown(socket.destroy);
  final reader = Reader(socket);
  // Include the first tunnel bytes or a second request in the same packet.
  final auth = _auth(proxy);
  final tail = connect
      ? forwarded
      : 'GET http://second.example/ HTTP/1.1\r\n$auth\r\n';
  socket.add(latin1.encode(request.replaceFirst('@auth', auth) + tail));
  if (connect) {
    const ready = 'HTTP/1.1 200 Connection Established\r\n\r\n';
    expect(ascii.decode(await reader.read(ready.length)), ready);
  }
  expect(ascii.decode(await reader.read(expectedReply.length)), expectedReply);
  socket.destroy();
  expect(await received.future, forwarded);
}

void main() {
  test('HTTP 代理只接受本实例的 Basic 凭据，407 不创建远端连接', () async {
    final api = ProxyApi(1);
    final proxy = await _start(api);
    final other = await _start(ProxyApi(1));
    expect(proxy.realm, isNot(other.realm));
    expect(proxy.realm, isNot(contains(proxy.password)));
    for (final credentials in [
      '',
      _auth(other),
      '${_auth(proxy)}${_auth(proxy)}',
      'Authorization: Basic abc\r\n',
    ]) {
      final result = await _reject(
        proxy,
        'CONNECT example.com:443 HTTP/1.1\r\n$credentials\r\n',
      );
      expect(result, startsWith('HTTP/1.1 407 '));
      expect(
        result,
        contains('Proxy-Authenticate: Basic realm="${proxy.realm}"\r\n'),
      );
      expect(result, isNot(contains(proxy.password)));
    }
    expect(api.calls, isEmpty);
  });

  test('无效目标或长度冲突在申请服务器票据之前拒绝', () async {
    final api = ProxyApi(1);
    final proxy = await _start(api);
    for (final command in [
      'CONNECT localhost HTTP/1.1',
      'CONNECT name:65536 HTTP/1.1',
      'GET /local HTTP/1.1',
      'GET https://example.com HTTP/1.1',
      'POST http://example.com HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2',
      'POST http://example.com HTTP/1.1\r\nContent-Length: 2\r\nTransfer-Encoding: chunked',
    ]) {
      final reply = await _reject(proxy, '$command\r\n${_auth(proxy)}\r\n');
      expect(reply, startsWith('HTTP/1.1 400 '));
    }
    expect(api.calls, isEmpty);
  });

  test(
    'HTTP 转发服务器 localhost 资源，保留路径和查询，过滤代理凭据和第二个请求',
    () => _exchange(
      host: 'localhost',
      port: 8080,
      request:
          'GET http://localhost:8080/app/main.js?v=3 HTTP/1.1\r\n'
          'Host: ignored:8080\r\n@authProxy-Connection: keep-alive\r\n'
          'Connection: keep-alive, X-Hop\r\nX-Hop: skip\r\nAccept: */*\r\n\r\n',
      forwarded:
          'GET /app/main.js?v=3 HTTP/1.1\r\nHost: localhost:8080\r\n'
          'Connection: close\r\naccept: */*\r\n\r\n',
    ),
  );

  test(
    'HTTP POST 保留站点身份和二进制请求体，限制转发长度',
    () => _exchange(
      host: 'dashboard.internal',
      port: 80,
      batch: false,
      request:
          'POST http://dashboard.internal HTTP/1.1\r\n@auth'
          'Authorization: Bearer example\r\nContent-Length: 4\r\n\r\n\x00\x01\xfe\xff',
      forwarded:
          'POST / HTTP/1.1\r\nHost: dashboard.internal\r\n'
          'Connection: close\r\nContent-Length: 4\r\nauthorization: Bearer example\r\n\r\n\x00\x01\xfe\xff',
    ),
  );

  test(
    'HTTP 分块上传仅转发正文，去掉尾部字段和随后请求',
    () => _exchange(
      host: '::1',
      port: 8000,
      request:
          'PUT http://[::1]:8000/upload HTTP/1.1\r\n@authTransfer-Encoding: chunked\r\n\r\n'
          '3\r\nabc\r\n1\r\nd\r\n0\r\nProxy-Authorization: secret\r\n\r\n',
      forwarded:
          'PUT /upload HTTP/1.1\r\nHost: [::1]:8000\r\n'
          'Connection: close\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n1\r\nd\r\n0\r\n\r\n',
    ),
  );

  test(
    'HTTPS CONNECT 经加密通道连接 IPv6，保留同包到达的握手字节',
    () => _exchange(
      host: '::1',
      port: 443,
      connect: true,
      request: 'CONNECT [::1]:443 HTTP/1.1\r\n@auth\r\n',
      forwarded: '\x16\x03\x01\x00\xff\x00',
    ),
  );

  test('服务端不可达时返回 502，不回落到本机目标', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    var connected = false;
    listener.listen((s) {
      connected = true;
      s.destroy();
    });
    final proxy = await _start(ProxyApi(1));
    final reply = await _reject(
      proxy,
      'CONNECT 127.0.0.1:${listener.port} HTTP/1.1\r\n${_auth(proxy)}\r\n',
    );
    expect(reply, startsWith('HTTP/1.1 502 '));
    expect(connected, isFalse);
  });
}
