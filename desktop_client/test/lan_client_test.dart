import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/lan_client.dart';

void main() {
  test('组网控制码校验', () {
    expect(LanClient.validKey('a0' * 32), isTrue);
    for (final invalid in ['', '00' * 31, 'xx' * 32, '00' * 33]) {
      expect(LanClient.validKey(invalid), isFalse);
    }
  });
  for (final forged in [true, false]) {
    test(forged ? '拒绝未经认证的本机响应' : '验证分段挑战、操作绑定和直连状态', () async {
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final nonce = List.generate(32, (i) => i);
      final key = List.filled(32, 0xab);
      final cmd = LanCommand.pause;
      final mac = Hmac(sha256, key);
      final result = LanClient.call('ab' * 32, cmd, port: listener.port);
      final socket = await listener.first;
      addTearDown(socket.destroy);
      socket.add(nonce.take(9).toList());
      await socket.flush();
      socket.add(nonce.skip(9).toList());
      final request = <int>[];
      await for (final bytes in socket) {
        request.addAll(bytes);
        if (request.length < 33) continue;
        expect(request, [
          2,
          ...mac.convert([
            ...ascii.encode('XLAN/1 request'),
            ...nonce,
            2,
          ]).bytes,
        ]);
        final body = utf8.encode(
          jsonEncode({
            'path': 'direct',
            'local': '10.2.3.1',
            'peer': '10.2.3.2',
            'sent': 10,
            'received': 9,
            'rtt_ms': 5,
            'relay_only': false,
          }),
        );
        socket.add([
          ...mac.convert([
            ...ascii.encode('XLAN/1 response'),
            ...nonce,
            forged ? 1 : 2,
            ...body,
          ]).bytes,
          ...body,
        ]);
        await socket.close();
        break;
      }
      if (forged) {
        await expectLater(result, throwsFormatException);
      } else {
        final state = await result;
        expect(state.online, isTrue);
        expect(state.peer, '10.2.3.2');
        expect(state.rtt, 5);
      }
    });
  }
}
