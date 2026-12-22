import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class _Channel {
  _Channel(this.key);
  final SecretKey key;
  final _aes = AesGcm.with256bits();
  int _counter = 0;

  Uint8List _nonce(int sequence) =>
      (ByteData(12)..setUint64(4, sequence)).buffer.asUint8List();

  Future<Uint8List> seal(List<int> plain) async {
    final iv = _nonce(_counter++);
    final box = await _aes.encrypt(plain, secretKey: key, nonce: iv);
    final frame = Uint8List(12 + box.cipherText.length + 16);
    frame.setRange(0, 12, iv);
    frame.setRange(12, frame.length - 16, box.cipherText);
    frame.setRange(frame.length - 16, frame.length, box.mac.bytes);
    return frame;
  }

  Future<Uint8List> open(dynamic raw) async {
    final frame = raw as List<int>;
    final iv = _nonce(_counter++);
    final data = Uint8List.fromList(frame);
    for (var i = 0; i < 12; i++) {
      if (data[i] != iv[i]) throw StateError('nonce out of order');
    }
    final plain = await _aes.decrypt(
      SecretBox(
        Uint8List.sublistView(data, 12, data.length - 16),
        nonce: iv,
        mac: Mac(Uint8List.sublistView(data, data.length - 16)),
      ),
      secretKey: key,
    );
    return Uint8List.fromList(plain);
  }
}

Uint8List _frame(int sequence, int width, int height, List<int> jpeg) {
  final data = ByteData(13 + jpeg.length);
  data.setUint8(0, 2);
  data.setUint32(1, sequence);
  data.setUint32(5, width);
  data.setUint32(9, height);
  final out = data.buffer.asUint8List();
  out.setRange(13, out.length, jpeg);
  return out;
}

Uint8List _h264Frame(int sequence, int width, int height, List<int> unit) {
  final data = ByteData(13 + unit.length);
  data.setUint8(0, 4);
  data.setUint32(1, sequence);
  data.setUint32(5, width);
  data.setUint32(9, height);
  final out = data.buffer.asUint8List();
  out.setRange(13, out.length, unit);
  return out;
}

const _h264Unit = [0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1e];

class _FakeDesktopServer {
  _FakeDesktopServer({this.platform = DesktopProtocol.mac});
  final DesktopProtocol platform;
  String get protocol => '${platform.name}desktop.aesgcm.v1';
  String get route => '${platform.name}-desktop';
  late HttpServer _server;
  final _secret = List<int>.generate(32, (i) => (i * 7 + 3) & 255);
  final _ticketBytes = List<int>.generate(32, (i) => (i * 13 + 9) & 255);
  final received = <Map<String, dynamic>>[];
  final _aes = AesGcm.with256bits();
  WebSocket? socket;
  _Channel? _c2s;
  _Channel? _s2c;
  String? receiveError;
  bool denyScreen = false;
  bool textPaste = false;
  String codec = 'jpeg';
  String? helloCodec;
  List<int>? picture = [0xff, 0xd8, 0xff, 0xd9];
  final operations = <Map<String, dynamic>>[];
  Completer<void>? helloSent;
  Object? httpError;
  Map<String, dynamic>? lastOperation;

  int get port => _server.port;
  String get keyHex =>
      _secret.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  String get ticket =>
      _ticketBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  Future<SecretKey> _derive(String info, List<int> salt) =>
      Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(_secret),
        nonce: salt,
        info: utf8.encode(info),
      );

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) {
      unawaited(_handle(request));
    });
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.uri.path == '/v1/challenge' && request.method == 'POST') {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'challenge': 'test-challenge'}));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/v1/call' && request.method == 'POST') {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        final challenge = body['challenge'] as String;
        final requestKey = await _derive(
          'api-ssh/v1/request',
          utf8.encode(challenge),
        );
        final iv = base64Decode(body['iv'] as String);
        final data = base64Decode(body['data'] as String);
        final plain = await _aes.decrypt(
          SecretBox(
            data.sublist(0, data.length - 16),
            nonce: iv,
            mac: Mac(data.sublist(data.length - 16)),
          ),
          secretKey: requestKey,
        );
        final operation = jsonDecode(utf8.decode(plain)) as Map;
        if (operation['op'] != '${platform.name}desktop') {
          fail('unexpected operation $operation');
        }
        lastOperation = Map<String, dynamic>.from(operation);
        operations.add(lastOperation!);
        _ticketBytes[0] = operations.length;
        final responseKey = await _derive(
          'api-ssh/v1/response',
          utf8.encode(challenge),
        );
        final responseIv = List<int>.filled(12, 4);
        final box = await _aes.encrypt(
          utf8.encode(
            jsonEncode({
              'ok': {
                'session': ticket,
                'ttl_seconds': 30,
                'protocol': protocol,
                'codec': codec,
              },
            }),
          ),
          secretKey: responseKey,
          nonce: responseIv,
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'challenge': challenge,
            'iv': base64Encode(responseIv),
            'data': base64Encode([...box.cipherText, ...box.mac.bytes]),
          }),
        );
        await request.response.close();
        return;
      }
      if (request.uri.path == '/v1/$route') {
        expect(request.uri.queryParameters['s'], ticket);
        expect(request.headers.value('origin'), 'http://127.0.0.1:$port');
        expect(request.headers.value('sec-websocket-protocol'), protocol);
        final ws = await WebSocketTransformer.upgrade(
          request,
          protocolSelector: (protocols) =>
              protocols.contains(protocol) ? protocol : null,
        );
        socket = ws;
        _c2s = _Channel(await _derive('api-ssh/v1/$route/c2s', _ticketBytes));
        _s2c = _Channel(await _derive('api-ssh/v1/$route/s2c', _ticketBytes));
        if (denyScreen) {
          await sendControl({
            't': 'error',
            'code': 'screen-recording',
            'message': '请先授权屏幕录制',
          });
        } else {
          await sendControl({
            't': 'hello',
            'platform': platform == DesktopProtocol.mac
                ? 'macos'
                : platform.name,
            'width': 200,
            'height': 100,
            'codec': helloCodec ?? codec,
            'accessibility': platform != DesktopProtocol.mac,
            'localCursor': platform != DesktopProtocol.mac,
            if (textPaste) 'textPaste': true,
          });
          if ((helloCodec ?? codec) == 'h264') {
            await _raw(_h264Frame(1, 200, 100, _h264Unit));
          } else if (picture != null) {
            await _raw(_frame(1, 200, 100, picture!));
          }
          helloSent?.complete();
          helloSent = null;
        }
        final channel = _c2s!;
        unawaited(() async {
          await for (final frame in ws) {
            try {
              final plain = await channel.open(frame);
              received.add(
                jsonDecode(utf8.decode(plain)) as Map<String, dynamic>,
              );
            } catch (error) {
              receiveError = '$error';
            }
          }
        }());
        return;
      }
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    } catch (error, stack) {
      httpError = '$error\n$stack';
    }
  }

  Future<void> _raw(List<int> plain) async {
    socket!.add(await _s2c!.seal(plain));
  }

  Future<void> sendControl(Map<String, Object?> message) =>
      _raw([1, ...utf8.encode(jsonEncode(message))]);

  Future<void> waitForMessages(int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (received.length < count) {
      if (receiveError != null) fail('server receive failed: $receiveError');
      if (httpError != null) fail('fake server failed: $httpError');
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting for $count messages, got $received');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> close() async {
    await socket?.close();
    await _server.close(force: true);
  }
}

// Test transport uses a local HTTP endpoint in place of the TLS server.
class _LoopbackSession extends RemoteDesktopSession {
  _LoopbackSession(super.api);

  @override
  bool get secure => true;
}

final _picture = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=',
);

Future<RemoteDesktopSession> _startSession(
  _FakeDesktopServer server, {
  bool silent = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  server.picture = silent ? null : _picture;
  await server.start();
  addTearDown(server.close);
  final api = ServerApi(
    ServerProfile(
      id: 'mac',
      name: 'mac',
      origin: 'http://127.0.0.1:${server.port}',
    ),
    server.keyHex,
  );
  addTearDown(api.close);
  final session = _LoopbackSession(api);
  addTearDown(session.close);
  await session.start(server.platform, 0);
  return session;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These tests use a real loopback HTTP server and WebSocket. The widget
  // binding replaces HttpClient globally; undo that for this transport test.
  HttpOverrides.global = null;

  const changed = MacDesktopSettings(width: 1920, height: 1080, fps: 60);

  Future<void> nextConnection(RemoteDesktopSession session) async {
    final previous = session.native;
    final ready = Completer<void>();
    void check() {
      if (session.native != null &&
          session.native != previous &&
          !ready.isCompleted) {
        ready.complete();
      }
    }

    session.addListener(check);
    try {
      await ready.future.timeout(const Duration(seconds: 10));
    } finally {
      session.removeListener(check);
    }
  }

  test('应用新设置并显示首帧后断流，自动按新参数重连，恢复输入', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final original = session.traffic;
    await session.changeNativeSettings(changed);
    final updated = session.traffic;
    expect(updated, isNot(same(original)));
    final recovered = nextConnection(session);
    await server.socket!.close();
    await recovered;
    expect(session.traffic, isNot(same(updated)));
    expect(server.operations, hasLength(3));
    final op = server.operations.last;
    expect([op['width'], op['height'], op['fps']], [1920, 1080, 60]);
    session.native!.pointer(0, 10, 20);
    await server.waitForMessages(1);
    expect(server.received.single['t'], 'pointer');
  });

  test('原生桌面按传输帧统计网速，停止后移除读数', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final traffic = session.traffic!;
    final down = Completer<void>(), up = Completer<void>();
    traffic.addListener(() {
      if (traffic.value.down > 0 && !down.isCompleted) down.complete();
      if (traffic.value.up > 0 && !up.isCompleted) up.complete();
    });
    session.native!.pointer(1, 10, 20);
    await Future.wait([down.future, up.future])
        .timeout(const Duration(seconds: 5));
    await session.stop();
    expect(session.traffic, isNull);
  });

  test('进入桌面时只有握手没有画面也会自动申请新票据', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server, silent: true);
    server.picture = _picture;
    await nextConnection(session);
    expect(server.operations, hasLength(2));
    expect(session.native!.usesH264, isFalse);
  });

  test('断线后重试失败会退避再连，用户退出会取消后续恢复', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final recovered = nextConnection(session);
    final hello = server.helloSent = Completer<void>();
    server.picture = [1, 2, 3];
    await server.socket!.close();
    await hello.future.timeout(const Duration(seconds: 3));
    server.picture = _picture;
    await recovered;
    expect(server.operations, hasLength(3));
    final disconnected = Completer<void>();
    session.addListener(() {
      if (!disconnected.isCompleted) disconnected.complete();
    });
    await server.socket!.close();
    await disconnected.future.timeout(const Duration(seconds: 2));
    await session.stop();
    await Future<void>.delayed(const Duration(milliseconds: 3200));
    expect(session.connected, isFalse);
    expect(server.operations, hasLength(3));
  });

  test('自动恢复正在等画面时点击应用，恢复完成后按用户新设置重连', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final hello = server.helloSent = Completer<void>();
    server.picture = null;
    await server.socket!.close();
    await hello.future.timeout(const Duration(seconds: 3));
    final changing = session.changeNativeSettings(changed);
    server.picture = _picture;
    await server._raw(_frame(1, 200, 100, _picture));
    await changing.timeout(const Duration(seconds: 4));
    expect(server.operations, hasLength(3));
    final op = server.operations.last;
    expect([op['width'], op['height'], op['fps']], [1920, 1080, 60]);
  });

  test('H.264 切换后仍收帧但画面冻结，申请关键帧并自动重连 JPEG', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    const channel = MethodChannel('simutil/h264');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 42;
      if (call.method == 'frames') return 1;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    server.codec = 'h264';
    await session.changeNativeSettings(changed);
    expect(session.native!.usesH264, isTrue);
    final recovered = nextConnection(session);
    server.codec = 'jpeg';
    await server._raw(_h264Frame(2, 200, 100, _h264Unit));
    await server.waitForMessages(1);
    expect(server.received.single, {'t': 'keyframe'});
    await recovered;
    expect(session.native!.usesH264, isFalse);
    expect(server.operations, hasLength(3));
    expect(server.operations.last.containsKey('codec'), isFalse);
    expect(server.operations.last['fps'], 60);
  });

  test('切换分辨率和帧率等首帧解码后才关闭旧连接并保存设置', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final previous = session.native;
    final socket = server.socket!;
    final hello = server.helloSent = Completer<void>();
    server.picture = null;
    final changing = session.changeNativeSettings(changed);
    await hello.future;
    previous!.pointer(0, 10, 20);
    await server.waitForMessages(1);
    expect(session.native, same(previous));
    expect(socket.readyState, WebSocket.open);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
    await server._raw(_frame(1, 200, 100, _picture));
    await changing;
    expect(session.native, isNot(same(previous)));
    expect(prefs.getString(prefs.getKeys().single), changed.encode());
    expect(server.operations, hasLength(2));
    await socket.done.timeout(const Duration(seconds: 2));
  });

  test('只调帧率时等 H.264 纹理可用后切换，无需再连 JPEG', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final previous = session.native;
    const channel = MethodChannel('simutil/h264');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var painted = false;
    final checked = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 42;
      if (call.method == 'frames') {
        if (!checked.isCompleted) checked.complete();
        return painted ? 1 : 0;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    server.codec = 'h264';
    final changing = session.changeNativeSettings(
      const MacDesktopSettings(fps: 30),
    );
    await checked.future;
    expect(session.native, same(previous));
    painted = true;
    await changing;
    expect(session.native!.textureId, 42);
    expect(server.operations, hasLength(2));
    expect(server.operations.last['fps'], 30);
  });

  test('H.264 首帧未显示时请求关键帧，超时后用新票据按相同设置重连 JPEG', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final previous = session.native;
    const channel = MethodChannel('simutil/h264');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final disposed = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 71;
      if (call.method == 'frames') return 0;
      if (call.method == 'dispose') disposed.add(call.arguments['id'] as int);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    server.codec = 'h264';
    final changing = session.changeNativeSettings(changed);
    await server.waitForMessages(1);
    expect(server.received.single, {'t': 'keyframe'});
    expect(session.native, same(previous));
    server.codec = 'jpeg';
    await changing.timeout(const Duration(seconds: 10));
    expect(disposed, [71]);
    expect(session.native, isNot(same(previous)));
    expect(session.native!.usesH264, isFalse);
    expect(server.operations, hasLength(3));
    expect(server.operations[1]['codec'], 'h264');
    expect(server.operations.last.containsKey('codec'), isFalse);
    for (final op in server.operations.skip(1)) {
      expect([op['width'], op['height'], op['fps']], [1920, 1080, 60]);
    }
  });

  test('重连连续失败保留原连接和偏好，手动断开取消待切换的画面', () async {
    final server = _FakeDesktopServer();
    final session = await _startSession(server);
    final previous = session.native;
    server.picture = [0, 1, 2];
    await expectLater(session.changeNativeSettings(changed), throwsA(anything));
    expect(server.operations, hasLength(3));
    expect(session.native, same(previous));
    previous!.pointer(0, 20, 25);
    await server.waitForMessages(1);
    server.picture = null;
    final hello = server.helloSent = Completer<void>();
    final changing = session.changeNativeSettings(changed);
    await hello.future;
    await session.stop();
    await changing;
    expect(session.connected, isFalse);
    expect(server.operations, hasLength(4));
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
  });

  test('Linux 仅在明确粘贴时传送本机文字，保持与后续按键的顺序', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var reads = 0;
    var text = '复制中文 📋\n' * 512;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      return {'text': text};
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final server = _FakeDesktopServer(platform: DesktopProtocol.linux)
      ..textPaste = true;
    final session = await _startSession(server);
    final client = session.native!;
    expect(client.textPaste, isTrue);
    await client.pasteText(stillFocused: () => false);
    expect(reads, 0);
    final paste = client.pasteText(shift: true);
    client.key(38, true);
    await paste;
    await server.waitForMessages(2);
    expect(server.received, [
      {'t': 'paste', 'text': text, 'shift': true},
      {'t': 'key', 'code': 38, 'down': true},
    ]);
    text = '汉' * 24000;
    await client.pasteText();
    text = '';
    await client.pasteText();
    client.key(38, false);
    await server.waitForMessages(3);
    expect(server.received.last, {'t': 'key', 'code': 38, 'down': false});
    expect(reads, 3);
  });

  test('Linux 桌面通过独立通道协商 H.264，丢帧时请求 IDR，重连可回退 JPEG', () async {
    const channel = MethodChannel('simutil/h264');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 81;
      if (call.method == 'frames') return 1;
      return null;
    });
    messenger.setMockMessageHandler('simutil/h264/decode', (message) async {
      expect(message!.buffer.asUint8List(message.offsetInBytes + 8), _h264Unit);
      return ByteData(1);
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMessageHandler('simutil/h264/decode', null);
    });
    final server = _FakeDesktopServer(platform: DesktopProtocol.linux)
      ..codec = 'h264';
    final session = await _startSession(server);
    expect(server.protocol, 'linuxdesktop.aesgcm.v1');
    expect(server.route, 'linux-desktop');
    expect(server.lastOperation!['op'], 'linuxdesktop');
    expect(server.lastOperation!['codec'], 'h264');
    final client = session.native!;
    expect(client.usesH264, isTrue);
    expect(client.localCursor, isTrue);
    expect(client.fileClipboard, isFalse);
    expect(client.textPaste, isFalse);
    await client.pasteText();
    expect(session.address, isNull);
    await server.waitForMessages(1);
    expect(server.received.single, {'t': 'keyframe'});
    client.pointer(4, 199, 99);
    client.key(38, true);
    client.key(38, false);
    client.scroll(100, -100, 0, 0);
    await server.waitForMessages(5);
    expect(server.received.skip(1), [
      {'t': 'pointer', 'x': 1.0, 'y': 1.0, 'b': 2},
      {'t': 'key', 'code': 38, 'down': true},
      {'t': 'key', 'code': 38, 'down': false},
      {'t': 'scroll', 'x': 0.0, 'y': 0.0, 'dx': -100.0, 'dy': 100.0},
    ]);
    server.helloCodec = 'jpeg';
    await session.changeNativeSettings(changed);
    expect(session.native!.usesH264, isFalse);
    expect(server.lastOperation!['op'], 'linuxdesktop');
    expect(server.lastOperation!['fps'], 60);
    expect(server.lastOperation!['width'], 1920);
  });

  test('Windows 原生桌面使用独立票据和 JPEG 通道，发送按键扫描码和绝对坐标', () async {
    final server = _FakeDesktopServer(platform: DesktopProtocol.windows);
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'win',
        name: 'win',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);
    final client = await NativeDesktopClient.connect(
      api,
      platform: DesktopProtocol.windows,
      settings: const NativeDesktopSettings(width: 1280, height: 720, fps: 15),
    );
    addTearDown(client.close);
    expect(server.lastOperation, {
      'op': 'windowsdesktop',
      'width': 1280,
      'height': 720,
      'fps': 15,
      'local_cursor': true,
    });
    expect(client.localCursor, isTrue);
    expect(client.usesH264, isFalse);
    expect(client.fileClipboard, isFalse);
    final gotFrame = Completer<Uint8List>();
    final running = client.run((frame) async => gotFrame.complete(frame));
    expect(await gotFrame.future.timeout(const Duration(seconds: 5)), [
      0xff,
      0xd8,
      0xff,
      0xd9,
    ]);
    client.pointer(4, 199, 99);
    client.pointer(0, 0, 0);
    client.key(0xe01d, true);
    client.key(0xe01d, false);
    client.scroll(20, -120, 199, 0);
    await server.waitForMessages(5);
    expect(server.received, [
      {'t': 'pointer', 'x': 1.0, 'y': 1.0, 'b': 2},
      {'t': 'pointer', 'x': 0.0, 'y': 0.0, 'b': 0},
      {'t': 'key', 'code': 0xe01d, 'down': true},
      {'t': 'key', 'code': 0xe01d, 'down': false},
      {'t': 'scroll', 'x': 1.0, 'y': 0.0, 'dx': -20.0, 'dy': 120.0},
    ]);
    await server.sendControl({'t': 'error', 'message': 'Windows 桌面已锁定'});
    await expectLater(
      running,
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('Windows 桌面已锁定'),
        ),
      ),
    );
  });

  test('原生 Mac 桌面完成握手、JPEG 帧和键鼠事件的双向加密传输', () async {
    final server = _FakeDesktopServer();
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'mac',
        name: 'mac',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);

    final client = await MacDesktopClient.connect(api);
    expect(server.lastOperation, {
      'op': 'macdesktop',
      'local_cursor': true,
      'width': 1440,
      'height': 0,
      'fps': 8,
    });
    expect(client.width, 200);
    expect(client.height, 100);
    expect(client.accessibility, isFalse);
    expect(client.localCursor, isFalse);

    final frames = <Uint8List>[];
    final gotFrame = Completer<void>();
    final running = client.run((jpeg) async {
      frames.add(jpeg);
      if (!gotFrame.isCompleted) gotFrame.complete();
    });
    await gotFrame.future.timeout(const Duration(seconds: 8));
    expect(frames.single, [0xff, 0xd8, 0xff, 0xd9]);

    for (var x = 0; x <= 100; x++) {
      client.pointer(0, x, 20);
    }
    client.pointer(1, 50, 25); // left button, VNC mask bit 0
    client.pointer(4, 20, 10); // right button, VNC mask bit 2 → Mac bit 1
    client.pointer(2, 20, 10); // middle button, VNC mask bit 1 → Mac bit 2
    client.key(0x04, true);
    client.key(0x04, false);
    client.scroll(2, 30, 50, 25);
    await server.waitForMessages(7);
    expect(server.received, [
      {'t': 'pointer', 'x': 0.5, 'y': 0.2, 'b': 0},
      {'t': 'pointer', 'x': 0.25, 'y': 0.25, 'b': 1},
      {'t': 'pointer', 'x': 0.1, 'y': 0.1, 'b': 2},
      {'t': 'pointer', 'x': 0.1, 'y': 0.1, 'b': 4},
      {'t': 'key', 'code': 4, 'down': true},
      {'t': 'key', 'code': 4, 'down': false},
      {'t': 'scroll', 'x': 0.25, 'y': 0.25, 'dx': -2.0, 'dy': -30.0},
    ]);

    await server.sendControl({'t': 'error', 'message': 'session ended'});
    await expectLater(
      running.timeout(const Duration(seconds: 8)),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('session ended'),
        ),
      ),
    );
  });

  test('自定义分辨率和刷新率随票据请求发送，并可持久化编解码', () async {
    const settings = MacDesktopSettings(width: 1920, height: 1080, fps: 15);
    expect(MacDesktopSettings.decode(settings.encode()), settings);
    expect(MacDesktopSettings.decode('bad'), isNull);
    expect(
      const MacDesktopSettings(width: 100, height: 0, fps: 8).valid,
      isFalse,
    );
    for (final fps in [90, 144]) {
      final high = MacDesktopSettings(fps: fps);
      expect(MacDesktopSettings.decode(high.encode()), high);
    }
    expect(const MacDesktopSettings(fps: 145).valid, isFalse);

    final server = _FakeDesktopServer();
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'mac',
        name: 'mac',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);

    final client = await MacDesktopClient.connect(api, settings: settings);
    expect(server.lastOperation, {
      'op': 'macdesktop',
      'local_cursor': true,
      'width': 1920,
      'height': 1080,
      'fps': 15,
    });
    expect(client.width, 200);
    client.close();
  });

  test('原生 Mac 桌面优先协商 H.264，解码器丢帧后请求关键帧', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('simutil/h264');
    final decoded = <Uint8List>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 7;
      return null;
    });
    messenger.setMockMessageHandler('simutil/h264/decode', (message) async {
      final bytes = message!.buffer.asUint8List(
        message.offsetInBytes,
        message.lengthInBytes,
      );
      expect(ByteData.sublistView(bytes).getInt64(0, Endian.little), 7);
      decoded.add(Uint8List.fromList(bytes.sublist(8)));
      // A non-empty reply tells H264Decoder that frames were dropped and
      // that the server should be asked for an IDR frame.
      return ByteData.sublistView(Uint8List.fromList([1]));
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMessageHandler('simutil/h264/decode', null);
    });

    final server = _FakeDesktopServer()..codec = 'h264';
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'mac',
        name: 'mac',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);

    final client = await MacDesktopClient.connect(api);
    expect(server.lastOperation!['codec'], 'h264');
    expect(client.usesH264, isTrue);
    expect(client.textureId, 7);

    final running = client.run((_) async => fail('H.264 会话不应收到 JPEG 回调'));
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (decoded.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(decoded, [_h264Unit]);
    await server.waitForMessages(1);
    expect(server.received.single, {'t': 'keyframe'});

    await server.sendControl({'t': 'error', 'message': 'session ended'});
    await expectLater(
      running.timeout(const Duration(seconds: 8)),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('session ended'),
        ),
      ),
    );
  });

  test('服务器未确认 H.264 时回退 JPEG 并释放纹理解码器', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('simutil/h264');
    var disposed = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 9;
      if (call.method == 'dispose') disposed += 1;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final server = _FakeDesktopServer();
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'mac',
        name: 'mac',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);

    final client = await MacDesktopClient.connect(api);
    expect(server.lastOperation!['codec'], 'h264');
    expect(client.usesH264, isFalse);
    expect(client.textureId, isNull);
    expect(disposed, 1);

    final frames = <Uint8List>[];
    final gotFrame = Completer<void>();
    final running = client.run((jpeg) async {
      frames.add(jpeg);
      if (!gotFrame.isCompleted) gotFrame.complete();
    });
    await gotFrame.future.timeout(const Duration(seconds: 8));
    expect(frames.single, [0xff, 0xd8, 0xff, 0xd9]);
    client.close();
    await running.catchError((_) {});
  });

  test('辅助程序无法使用 H.264 时在握手后回退 JPEG', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('simutil/h264');
    var disposed = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 11;
      if (call.method == 'dispose') disposed += 1;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
    });

    final server = _FakeDesktopServer()
      ..codec = 'h264'
      ..helloCodec = 'jpeg';
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'mac',
        name: 'mac',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);

    final client = await MacDesktopClient.connect(api);
    expect(server.lastOperation!['codec'], 'h264');
    expect(client.usesH264, isFalse);
    expect(disposed, 1);

    final gotFrame = Completer<void>();
    final running = client.run((jpeg) async {
      expect(jpeg, [0xff, 0xd8, 0xff, 0xd9]);
      if (!gotFrame.isCompleted) gotFrame.complete();
    });
    await gotFrame.future.timeout(const Duration(seconds: 8));
    client.close();
    try {
      await running;
    } catch (_) {}
  });

  test('缺少屏幕录制权限时握手错误直接反馈给调用方', () async {
    final server = _FakeDesktopServer()..denyScreen = true;
    await server.start();
    addTearDown(server.close);
    final api = ServerApi(
      ServerProfile(
        id: 'mac',
        name: 'mac',
        origin: 'http://127.0.0.1:${server.port}',
      ),
      server.keyHex,
    );
    addTearDown(api.close);

    await expectLater(
      MacDesktopClient.connect(api),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('屏幕录制'),
        ),
      ),
    );
  });
}
