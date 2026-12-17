import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_mobile/api.dart';

class _HttpClient extends Fake implements HttpClient {
  @override
  Duration? connectionTimeout;

  @override
  bool Function(X509Certificate, String, int)? badCertificateCallback;

  @override
  void close({bool force = false}) {}
}

class _Certificate extends Fake implements X509Certificate {}

void main() {
  const address = 'https://ops.example.test:8443/api';
  final secret = '00' * 32;
  final certificate = _Certificate();

  test('证书例外只对选中主机和端口生效，终端与诊断使用相同限制', () {
    final clients = <_HttpClient>[];
    HttpOverrides.runZoned(
      () {
        final api = ServerApi(address, secret, allowInvalidCertificate: true);
        final stream = PlaygroundStream(api);
        final terminal = TerminalSession(api);
        expect(clients, hasLength(3));
        for (final client in clients) {
          final accepts = client.badCertificateCallback!;
          expect(accepts(certificate, 'ops.example.test', 8443), isTrue);
          expect(accepts(certificate, 'ops.example.test', 443), isFalse);
          expect(accepts(certificate, 'other.example.test', 8443), isFalse);
        }
        terminal.close();
        stream.close();
        api.close();
        clients.clear();
        final strict = ServerApi(address, secret);
        PlaygroundStream(strict).close();
        TerminalSession(strict).close();
        strict.close();
        ServerApi(
          'http://localhost:8010',
          secret,
          allowInvalidCertificate: true,
        ).close();
        expect(clients, hasLength(4));
        for (final client in clients) {
          expect(client.badCertificateCallback, isNull);
        }
      },
      createHttpClient: (_) {
        final client = _HttpClient();
        clients.add(client);
        return client;
      },
    );
  });
}
