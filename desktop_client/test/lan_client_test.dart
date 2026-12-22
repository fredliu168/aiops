import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/lan_client.dart';

void main() {
  test('仅识别与 Windows 应用同目录的完整组网工具包', () async {
    final home = await Directory.systemTemp.createTemp('星巡 网络测试 ');
    addTearDown(() => home.delete(recursive: true));
    final app = File.fromUri(home.uri.resolve('xingxun_desktop.exe'));
    final tools = Directory.fromUri(home.uri.resolve('lan'));
    expect(await WindowsLanTools.locate(app), isNull);
    await tools.create();
    for (final name in [
      'xingxun-lan.exe',
      'WINTUN-LICENSE.txt',
      'SHA256SUMS',
      'Manage.ps1',
      'Install.cmd',
      'PanelKey.cmd',
      'Start.cmd',
      'Stop.cmd',
      'Uninstall.cmd',
    ]) {
      await File.fromUri(tools.uri.resolve(name)).writeAsString('fixture');
    }
    expect(await WindowsLanTools.locate(app), isNull);
    final driver = File.fromUri(tools.uri.resolve('wintun.dll'));
    await driver.create();
    expect(await WindowsLanTools.locate(app), isNull);
    await driver.writeAsString('fixture');
    expect((await WindowsLanTools.locate(app))?.path, tools.path);
    if (!Platform.isWindows) {
      await driver.delete();
      await Link(driver.path)
          .create(tools.uri.resolve('Install.cmd').toFilePath());
      expect(await WindowsLanTools.locate(app), isNull);
    }
  });

  test('组网控制码校验', () {
    expect(LanClient.validKey('a0' * 32), isTrue);
    for (final invalid in ['', '00' * 31, 'xx' * 32, '00' * 33]) {
      expect(LanClient.validKey(invalid), isFalse);
    }
  });
  for (final (path, relayOnly, online) in const [
    (null, false, false),
    ('direct', false, true),
    ('relay', false, true),
    ('relay', true, true),
    ('waiting', false, false),
    ('paused', false, false),
  ]) {
    final forged = path == null;
    test(forged ? '拒绝未经认证的本机响应' : '认证组网路径 $path，强制中转 $relayOnly', () async {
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
            'path': path ?? 'direct',
            'local': '10.2.3.1',
            'peer': '10.2.3.2',
            'sent': 10,
            'received': 9,
            'rtt_ms': 5,
            'relay_only': relayOnly,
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
        expect(state.path, path);
        expect(state.online, online);
        expect(state.relayOnly, relayOnly);
        expect(state.peer, '10.2.3.2');
        expect(state.rtt, 5);
      }
    });
  }
}
