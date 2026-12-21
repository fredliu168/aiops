import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';
import 'package:xingxun_desktop/rdp_client.dart';
import 'package:xingxun_desktop/vnc_client.dart';

void main() {
  Future<ServerSocket> listen() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    return server;
  }

  test('内置 RDP 通过本地隧道发起 X.224 协商，断开后结束', () async {
    final server = await listen();
    final peer = server.first;
    final rdp = RdpClient(
      server.port,
      'desktop.invalid',
      r'lab\demo',
      'test-only',
    );
    addTearDown(rdp.close);
    final socket = await peer.timeout(const Duration(seconds: 8));
    final greeting = await socket.expand((b) => b).take(6).toList();
    expect(greeting.take(2), [3, 0]);
    expect(greeting[5], 0xe0);
    socket.destroy();
    await expectLater(
      rdp
          .run((_, _, _) async {}, (_) async => false)
          .timeout(const Duration(seconds: 8)),
      throwsStateError,
    );
  });

  test('VNC 请求密码时不自动降级为无认证，空密码不尝试登录', () async {
    for (final needsPassword in [true, false]) {
      final server = await listen();
      final peer = server.first;
      final client = VncClient(await Socket.connect('127.0.0.1', server.port));
      addTearDown(client.close);
      final remote = await peer;
      addTearDown(remote.destroy);
      remote.add([...ascii.encode('RFB 003.008\n'), 1, needsPassword ? 2 : 1]);
      await expectLater(
        client.initialize(needsPassword ? '' : 'test'),
        throwsFormatException,
      );
      client.close();
    }
  });

  test('Mac VNC 区分专用密码被拒绝与尝试次数过多', () async {
    for (final result in [1, 2]) {
      final server = await listen();
      final peer = server.first;
      final client = VncClient(await Socket.connect('127.0.0.1', server.port));
      addTearDown(client.close);
      final remote = await peer;
      addTearDown(remote.destroy);
      remote.add([
        ...ascii.encode('RFB 003.889\n'),
        2,
        30,
        2,
        ...List.filled(16, 0),
        0,
        0,
        0,
        result,
      ]);
      await expectLater(
        client.initialize('test'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains(result == 1 ? 'VNC 专用密码' : '尝试次数过多'),
          ),
        ),
      );
    }
  });

  test('VNC 3.8 密码认证、原始像素、局部刷新与键鼠事件', () async {
    final server = await listen();
    final peer = server.first;
    var port = server.port;
    final origin = Platform.environment['BROWSER_PROXY_TEST_ORIGIN'];
    final key = Platform.environment['BROWSER_PROXY_TEST_KEY'];
    if (origin == 'https://127.0.0.1:38742' && key != null) {
      final api = ServerApi(
        ServerProfile(
          id: 'vnc',
          name: 'vnc',
          origin: origin!,
          allowInvalidCertificate: true,
        ),
        key,
      );
      addTearDown(api.close);
      final session = api.portMappings.desktop;
      await session.start(DesktopProtocol.vnc, server.port);
      port = int.parse(session.address!.split(':').last);
    }
    final client = VncClient(await Socket.connect('127.0.0.1', port));
    addTearDown(client.close);
    final remote = await peer;
    addTearDown(remote.destroy);
    final received = StreamIterator(remote.expand<int>((b) => b));
    Future<List<int>> read(int size) async {
      final data = <int>[];
      while (data.length < size) {
        if (!await received.moveNext()) fail('Unexpected EOF');
        data.add(received.current);
      }
      return data;
    }

    final greeting = ascii.encode('RFB 003.008\n');
    remote.add([...greeting, 1, 2, ...List.generate(16, (i) => i)]);
    final init = client.initialize('password');
    expect(await read(13), [...greeting, 2]);
    expect(await read(16), [
      0xb8,
      0x66,
      0x92,
      0x41,
      0x25,
      0xc8,
      0xee,
      0xbb,
      0x9d,
      0xeb,
      0xc1,
      0xdb,
      0x61,
      0xc5,
      0x38,
      0xe2,
    ]);
    remote.add([0, 0, 0, 0, 0, 2, 0, 1, ...List.filled(20, 0)]);
    await init;
    expect((await read(33)).first, 1);
    var frames = 0;
    final loop = client.run(() async {
      frames++;
      expect(client.pixels, [1, 2, 3, 255, frames == 1 ? 4 : 9, 5, 6, 255]);
      client.pointer(1, 1, 0);
      client.key(0xff0d, true);
    });
    for (final i in [0, 1]) {
      expect(await read(10), [3, i, 0, 0, 0, 0, 0, 2, 0, 1]);
      remote.add([0, 0, 0, 1, 0, i, 0, 0, 0, 2 - i, 0, 1, 0, 0, 0, 0]);
      remote.add([
        if (i == 0) ...[1, 2, 3, 0],
        i == 0 ? 4 : 9,
        5,
        6,
        0,
      ]);
      expect(await read(14), [5, 1, 0, 1, 0, 0, 4, 1, 0, 0, 0, 0, 255, 13]);
    }
    expect(frames, 2);
    await read(10);
    remote.add([0, 0, 0, 1, 0, 0, 0, 0, 0, 3, 0, 1, 0, 0, 0, 0]);
    await expectLater(loop, throwsFormatException);
  });
}
