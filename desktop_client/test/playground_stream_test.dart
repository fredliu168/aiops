import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  for (final mode in ['done', 'skipped', 'interrupted']) {
    test('encrypted desktop Playground stream $mode', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      const challenge = 'test-challenge';
      final secret = List.filled(32, 23);
      final key = secret.map((b) => b.toRadixString(16)).join();
      final api = ServerApi(
        ServerProfile(
          id: '1',
          name: 'test',
          origin: 'http://127.0.0.1:${server.port}',
        ),
        key,
      );
      final chat = PlaygroundStream(api);
      addTearDown(() async {
        chat.close();
        api.close();
        await server.close(force: true);
      });
      final cipher = AesGcm.with256bits();
      Future<SecretKey> derive(String direction) =>
          Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
            secretKey: SecretKey(secret),
            nonce: utf8.encode(challenge),
            info: utf8.encode('api-ssh/v1/$direction'),
          );
      server.listen((req) async {
        final response = req.response;
        if (req.uri.path == '/v1/challenge') {
          response.write(jsonEncode({'challenge': challenge}));
        } else {
          final request = jsonDecode(await utf8.decoder.bind(req).join());
          final encrypted = base64Decode(request['data']);
          final payload = await cipher.decrypt(
            SecretBox(
              encrypted.sublist(0, encrypted.length - 16),
              nonce: base64Decode(request['iv']),
              mac: Mac(encrypted.sublist(encrypted.length - 16)),
            ),
            secretKey: await derive('request'),
          );
          expect(jsonDecode(utf8.decode(payload))['model'], 'local');
          var sequence = mode == 'skipped' ? 1 : 0;
          for (final type in ['delta', if (mode != 'interrupted') 'done']) {
            final nonce = (ByteData(
              12,
            )..setUint64(4, sequence++)).buffer.asUint8List();
            final box = await cipher.encrypt(
              utf8.encode(jsonEncode({'type': type, 'text': '你好'})),
              secretKey: await derive('response'),
              nonce: nonce,
            );
            response.writeln(
              jsonEncode({
                'challenge': challenge,
                'iv': base64Encode(nonce),
                'data': base64Encode([...box.cipherText, ...box.mac.bytes]),
              }),
            );
          }
        }
        await response.close();
      });
      final events = <String>[];
      final result = chat.read({
        'model': 'local',
      }, (event) => events.add(event['type']));
      if (mode == 'done') {
        expect((await result)['text'], '你好');
        expect(events, ['delta', 'done']);
      } else {
        await expectLater(result, throwsFormatException);
      }
    });
  }
}
