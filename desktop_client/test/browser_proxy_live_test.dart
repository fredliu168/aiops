import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  final origin = Platform.environment['BROWSER_PROXY_TEST_ORIGIN'];
  final secret = Platform.environment['BROWSER_PROXY_TEST_KEY'];
  test('通过真实 Rust 服务转发 HTTP 请求', () async {
    final api = ServerApi(
      ServerProfile(
        id: 'live',
        name: 'live',
        origin: origin!,
        allowInvalidCertificate: true,
      ),
      secret!,
    );
    final errors = <String>[];
    final proxy = BrowserProxyServer(api, onError: errors.add);
    await proxy.start();
    addTearDown(() async {
      await proxy.close();
      api.close();
    });
    final socket = await Socket.connect('127.0.0.1', proxy.port);
    addTearDown(socket.destroy);
    final iterator = StreamIterator<Uint8List>(socket);
    final pending = <int>[];
    Future<List<int>> read(int count) async {
      while (pending.length < count) {
        if (!await iterator.moveNext().timeout(const Duration(seconds: 30))) {
          throw StateError('EOF $errors');
        }
        pending.addAll(iterator.current);
      }
      final bytes = pending.sublist(0, count);
      pending.removeRange(0, count);
      return bytes;
    }

    socket.add([5, 1, 2]);
    expect(await read(2), [5, 2]);
    socket.add([
      1,
      7,
      ...utf8.encode('browser'),
      proxy.password.length,
      ...utf8.encode(proxy.password),
    ]);
    expect(await read(2), [1, 0]);
    const host = 'example.com';
    socket.add([5, 1, 0, 3, host.length, ...utf8.encode(host), 0, 80]);
    expect((await read(10))[1], 0, reason: errors.join('\n'));
    socket.add(
      utf8.encode('GET / HTTP/1.1\r\nHost: $host\r\nConnection: close\r\n\r\n'),
    );
    expect(utf8.decode(await read(12)), startsWith('HTTP/1.'));
    expect(errors, isEmpty);
  }, skip: origin == null || secret == null);
}
