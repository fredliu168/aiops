// Opt-in integration tests. Target must serve GET /health with HTTP 200.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

class MeasuredApi extends ServerApi {
  MeasuredApi(String origin, String key, this.legacy)
    : super(
        ServerProfile(
          id: 'measure',
          name: '159',
          origin: origin,
          allowInvalidCertificate: true,
        ),
        key,
      );
  final bool legacy;
  int requests = 0;
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (legacy && op['op'] == 'browserproxytickets') throw StateError('请求格式无效');
    requests++;
    return super.call(op, prefix: prefix);
  }
}

Future<void> request(BrowserProxyServer proxy, String host, int port) async {
  final socket = await Socket.connect('127.0.0.1', proxy.port);
  final iterator = StreamIterator<Uint8List>(socket), pending = <int>[];
  Future<List<int>> read(int n) async {
    while (pending.length < n) {
      if (!await iterator.moveNext().timeout(const Duration(seconds: 20))) {
        throw StateError('EOF');
      }
      pending.addAll(iterator.current);
    }
    final part = pending.sublist(0, n);
    pending.removeRange(0, n);
    return part;
  }

  try {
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
    socket.add([
      5,
      1,
      0,
      3,
      host.length,
      ...utf8.encode(host),
      port >> 8,
      port & 255,
    ]);
    expect((await read(10))[1], 0);
    socket.add(
      utf8.encode(
        'GET /health HTTP/1.1\r\nHost: $host\r\nConnection: close\r\n\r\n',
      ),
    );
    expect(utf8.decode(await read(15)), startsWith('HTTP/1.1 200'));
  } finally {
    socket.destroy();
    await iterator.cancel();
  }
}

void main() {
  final origin = Platform.environment['BROWSER_PROXY_TEST_ORIGIN'] ?? '';
  final key = Platform.environment['BROWSER_PROXY_TEST_KEY'] ?? '';
  final targetHost =
      Platform.environment['BROWSER_PROXY_TEST_TARGET_HOST'] ?? '127.0.0.1';
  final targetPort = int.parse(
    Platform.environment['BROWSER_PROXY_TEST_TARGET_PORT'] ?? '8010',
  );
  final skip = origin.isEmpty || key.isEmpty;
  test(
    'v1/v2 actual server proxy authentication A/B',
    () async {
      final results = <Map<String, Object>>[];
      for (final legacy in [true, false]) {
        final api = MeasuredApi(origin, key, legacy), errors = <String>[];
        final proxy = BrowserProxyServer(api, onError: errors.add);
        await proxy.start();
        try {
          if (!legacy) await BrowserProxyTickets.forApi(api).warm();
          final watch = Stopwatch()..start();
          for (var i = 0; i < 6; i++) {
            await request(proxy, targetHost, targetPort);
          }
          results.add({
            'protocol': legacy ? 'v1' : 'v2',
            'connections': 6,
            'authenticatedAPIcalls': api.requests,
            'elapsedMs': watch.elapsedMilliseconds,
            'prewarmed': !legacy,
          });
          expect(errors, isEmpty);
          expect(api.requests, legacy ? 6 : 1);
        } finally {
          await proxy.close();
          api.close();
        }
      }
      // ignore: avoid_print
      print('PROXY_AB ${jsonEncode(results)}');
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'v2 protocol mismatch, encrypted target, replay rejection',
    () async {
      final api = MeasuredApi(origin, key, false);
      final client = HttpClient()
        ..badCertificateCallback = (_, h, p) =>
            h == Uri.parse(origin).host && p == Uri.parse(origin).port;
      addTearDown(() {
        api.close();
        client.close(force: true);
      });
      final result = await api.call({'op': 'browserproxytickets', 'count': 2});
      expect(result['protocol'], 'tcp.aesgcm.v2');
      final sessions = List<String>.from(result['sessions']);
      Future<WebSocket> connect(String s, String protocol) => WebSocket.connect(
        Uri.parse(origin)
            .replace(
              scheme: 'wss',
              path: '/v1/browser-proxy',
              queryParameters: {'s': s},
            )
            .toString(),
        protocols: [protocol],
        headers: {'Origin': origin},
        customClient: client,
      );
      await expectLater(
        connect(sessions[0], 'tcp.aesgcm.v1'),
        throwsA(isA<WebSocketException>()),
      );
      final ws = await connect(sessions[0], 'tcp.aesgcm.v2');
      final frames = StreamIterator<dynamic>(ws);
      List<int> hex(String x) => [
        for (var i = 0; i < x.length; i += 2)
          int.parse(x.substring(i, i + 2), radix: 16),
      ];
      final out = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(hex(key)),
        nonce: hex(sessions[0]),
        info: utf8.encode('api-ssh/v1/proxy/c2s'),
      );
      final incoming = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
          .deriveKey(
            secretKey: SecretKey(hex(key)),
            nonce: hex(sessions[0]),
            info: utf8.encode('api-ssh/v1/proxy/s2c'),
          );
      final aes = AesGcm.with256bits(), nonce = List<int>.filled(12, 0);
      final sealed = await aes.encrypt(
        utf8.encode(jsonEncode({'host': targetHost, 'port': targetPort})),
        secretKey: out,
        nonce: nonce,
      );
      ws.add([...nonce, ...sealed.cipherText, ...sealed.mac.bytes]);
      expect(
        await frames.moveNext().timeout(const Duration(seconds: 20)),
        isTrue,
      );
      final frame = List<int>.from(frames.current as List);
      expect(
        utf8.decode(
          await aes.decrypt(
            SecretBox(
              frame.sublist(12, frame.length - 16),
              nonce: frame.sublist(0, 12),
              mac: Mac(frame.sublist(frame.length - 16)),
            ),
            secretKey: incoming,
          ),
        ),
        'OK',
      );
      await ws.close();
      await frames.cancel();
      await expectLater(
        connect(sessions[0], 'tcp.aesgcm.v2'),
        throwsA(isA<WebSocketException>()),
      );
      final bad = await connect(sessions[1], 'tcp.aesgcm.v2');
      final messages = bad.toList();
      bad.add(List<int>.filled(32, 0));
      expect(await messages.timeout(const Duration(seconds: 15)), isEmpty);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
