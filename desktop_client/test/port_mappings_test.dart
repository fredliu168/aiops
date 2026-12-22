import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';
import 'package:xingxun_desktop/rdp_client.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  final origin = Platform.environment['BROWSER_PROXY_TEST_ORIGIN'];
  final key = Platform.environment['BROWSER_PROXY_TEST_KEY'];
  Future<PortMappings> open(String url) async {
    final api = ServerApi(
      ServerProfile(
        id: 'test',
        name: 'test',
        origin: url,
        allowInvalidCertificate: true,
      ),
      key ?? '00' * 32,
    );
    addTearDown(api.close);
    await api.portMappings.load();
    return api.portMappings;
  }

  test('旧端口配置可改名、改端口并保留其他映射', () async {
    SharedPreferences.setMockInitialValues({
      'tcpMappings.test.https://localhost': <String>['51235:22', '51000:8000'],
    });
    final m = await open('https://localhost');
    expect(m.nameOf(51235), 'SSH');
    await expectLater(m.edit(51235, 51000, 2222, 'test'), throwsStateError);
    await m.edit(51235, 51236, 2222, 'SSH:work');
    final restored = await open('https://localhost');
    expect(restored.nameOf(51236), 'SSH:work');
    expect(restored.rules, {51236: 2222, 51000: 8000});
  });

  test('多条映射按服务器保存，拒绝非法、重复和非 HTTPS 启动', () async {
    final m = await open('http://localhost');
    await m.add(51235, 22);
    await m.add(51236, 8080);
    await expectLater(m.add(51235, 23), throwsStateError);
    await expectLater(m.add(0, 22), throwsStateError);
    await expectLater(m.add(1, 65536), throwsStateError);
    await expectLater(m.start(51235), throwsStateError);
    expect((await open('http://localhost')).rules, {51235: 22, 51236: 8080});
    expect((await open('https://localhost')).rules, isEmpty);
    await m.remove(51235);
    expect((await open('http://localhost')).rules, {51236: 8080});
  });
  Future<ServerSocket> bind() async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(s.close);
    return s;
  }

  test('端口冲突后可重试，关闭连接会释放监听', () async {
    final m = await open('https://localhost');
    final s = await bind();
    final port = s.port;
    await m.add(port, 22);
    await expectLater(m.start(port), throwsA(isA<SocketException>()));
    await s.close();
    await m.start(port);
    expect(m.active(port), isTrue);
    m.api.close();
    expect(m.active(port), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await (await ServerSocket.bind('127.0.0.1', port)).close();
  });
  test('远程桌面只允许 HTTPS，临时监听独立于持久映射', () async {
    final insecure = (await open('http://localhost')).desktop;
    await expectLater(
      insecure.start(DesktopProtocol.rdp, 3389),
      throwsStateError,
    );
    await expectLater(insecure.start(DesktopProtocol.mac, 0), throwsStateError);
    await expectLater(
      insecure.start(DesktopProtocol.linux, 0),
      throwsStateError,
    );
    await expectLater(
      insecure.start(DesktopProtocol.windows, 0),
      throwsStateError,
    );
    final m = await open('https://localhost');
    final session = m.desktop;
    await expectLater(
      session.start(DesktopProtocol.vnc, 65536),
      throwsStateError,
    );
    for (final type in DesktopProtocol.values.where((type) => !type.native)) {
      await session.start(type, type.port);
      expect(session.protocol, type);
      expect(session.traffic, isNotNull);
      expect(session.address, startsWith('127.0.0.1:'));
      expect(m.rules, isEmpty);
      final port = int.parse(session.address!.split(':').last);
      await expectLater(session.start(type, type.port), throwsStateError);
      await session.stop();
      expect(session.traffic, isNull);
      await (await ServerSocket.bind('127.0.0.1', port)).close();
    }
    await session.start(DesktopProtocol.rdp, 3389);
    m.api.close();
    expect(session.address, isNull);
    await expectLater(
      session.start(DesktopProtocol.rdp, 3389),
      throwsStateError,
    );
  });
  test('通过 HTTPS 同时转发两个独立 TCP 服务', () async {
    final m = await open(origin!);
    Future<int> forward(int marker) async {
      final target = await bind();
      target.listen((s) {
        s.add([marker]);
        s.listen(s.add, onDone: s.destroy);
      });
      final local = await bind();
      final port = local.port;
      await local.close();
      await m.add(port, target.port);
      await m.start(port);
      return port;
    }

    final a = await forward(22), b = await forward(80);
    Future<void> check(int port, int marker) async {
      final s = await Socket.connect('127.0.0.1', port);
      try {
        s.add([0, 255, 42]);
        expect(
          await s
              .expand((b) => b)
              .take(4)
              .toList()
              .timeout(const Duration(seconds: 8)),
          [marker, 0, 255, 42],
        );
      } finally {
        s.destroy();
      }
    }

    await Future.wait([check(a, 22), check(b, 80)]);
    final desktop = await bind();
    desktop.listen((s) {
      s.add([82]);
      s.listen(s.add, onDone: s.destroy);
    });
    await m.desktop.start(DesktopProtocol.vnc, desktop.port);
    final traffic = m.desktop.traffic!;
    final down = Completer<void>(), up = Completer<void>();
    traffic.addListener(() {
      if (traffic.value.down > 0 && !down.isCompleted) down.complete();
      if (traffic.value.up > 0 && !up.isCompleted) up.complete();
    });
    await check(int.parse(m.desktop.address!.split(':').last), 82);
    await Future.wait([down.future, up.future])
        .timeout(const Duration(seconds: 5));
    await m.desktop.stop();
    await m.stop(a);
    await check(b, 80);
  }, skip: origin == null || !origin.startsWith('https://') || key == null);

  // Local IronRDP example server with its default test-only credentials.
  final fingerprint = Platform.environment['RDP_FIXTURE_SHA256'];
  test(
    'HTTPS 隧道连接本地 RDP 测试服务，核对证书并接收桌面',
    () async {
      final m = await open(origin!);
      await m.desktop.start(DesktopProtocol.rdp, 38743);
      final client = RdpClient(
        int.parse(m.desktop.address!.split(':').last),
        Uri.parse(origin).host,
        'user',
        'pass',
      );
      addTearDown(client.close);
      var frames = 0;
      var checked = false;
      await client
          .run(
            (pixels, width, height) async {
              expect(pixels.length, width * height * 4);
              expect(pixels[3], 255);
              if (++frames == 1) {
                client.pointer(1, 20, 30);
                client.pointer(0, 20, 30);
                client.key(0x1e, true);
                client.key(0x1e, false);
              } else {
                client.close();
              }
            },
            (hash) async {
              checked = hash == fingerprint;
              return checked;
            },
          )
          .timeout(const Duration(seconds: 20));
      expect(checked, isTrue);
      expect(frames, 2);
    },
    skip:
        fingerprint == null ||
        origin != 'https://127.0.0.1:38742' ||
        key == null,
  );
}
