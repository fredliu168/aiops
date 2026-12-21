part of 'main.dart';

/// Native macOS desktop streamed by the Xingxun server.
///
/// The server captures the Mac display and injects input itself (ScreenCaptureKit
/// plus CGEvent), so no Screen Sharing, VNC or RDP service is needed. Frames
/// arrive as JPEG over the authenticated `/v1/mac-desktop` WebSocket.
class MacDesktopClient implements DesktopTransport {
  MacDesktopClient._(
    this._socket,
    this._frames,
    this._sendKey,
    this._receiveKey,
  );

  static const protocol = 'macdesktop.aesgcm.v1';
  final WebSocket _socket;
  final StreamIterator<dynamic> _frames;
  final SecretKey _sendKey;
  final SecretKey _receiveKey;
  final _cipher = AesGcm.with256bits();
  int _sent = 0;
  int _received = 0;
  bool _closed = false;
  bool _decoding = false;
  Uint8List? _latestFrame;
  Object? _pumpFailure;
  Future<void> _sendQueue = Future.value();
  int width = 0;
  int height = 0;
  bool accessibility = true;

  /// Connect through the server and wait for the capture helper's hello.
  ///
  /// Throws [StateError] carrying the server's permission guidance when the
  /// Mac does not allow screen recording.
  static Future<MacDesktopClient> connect(ServerApi api) async {
    final result = await api.call({'op': 'macdesktop'});
    if (result is! Map || result['session'] is! String) {
      throw StateError('服务器返回了无效的 Mac 桌面票据');
    }
    final session = result['session'] as String;
    final salt = ServerApi._decodeHex(session);
    Future<SecretKey> derive(String direction) =>
        Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
          secretKey: SecretKey(api._secret),
          nonce: salt,
          info: utf8.encode('api-ssh/v1/mac-desktop/$direction'),
        );
    final keys = await Future.wait([derive('c2s'), derive('s2c')]);
    final endpoint = api._endpoint('/v1/mac-desktop');
    final ws = await WebSocket.connect(
      endpoint
          .replace(
            scheme: endpoint.scheme == 'https' ? 'wss' : 'ws',
            queryParameters: {'s': session},
          )
          .toString(),
      protocols: [protocol],
      headers: {'Origin': endpoint.origin},
      customClient: api._http,
    ).timeout(const Duration(seconds: 20));
    final client = MacDesktopClient._(
      ws,
      StreamIterator<dynamic>(ws),
      keys[0],
      keys[1],
    );
    try {
      await client._readHello().timeout(const Duration(seconds: 25));
      return client;
    } catch (_) {
      client.close();
      rethrow;
    }
  }

  Uint8List _nonce(int sequence) =>
      (ByteData(12)..setUint64(4, sequence)).buffer.asUint8List();

  Future<Uint8List> _open(dynamic frame) async {
    if (frame is! List<int> || frame.length < 28) {
      throw const FormatException('Mac 桌面帧格式无效');
    }
    final data = frame is Uint8List ? frame : Uint8List.fromList(frame);
    final iv = _nonce(_received++);
    for (var i = 0; i < 12; i++) {
      if (data[i] != iv[i]) throw const FormatException('Mac 桌面帧序号无效');
    }
    final plain = await _cipher.decrypt(
      SecretBox(
        Uint8List.sublistView(data, 12, data.length - 16),
        nonce: iv,
        mac: Mac(Uint8List.sublistView(data, data.length - 16)),
      ),
      secretKey: _receiveKey,
    );
    return Uint8List.fromList(plain);
  }

  Map<String, dynamic> _control(Uint8List payload) {
    final value = jsonDecode(utf8.decode(payload.sublist(1)));
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Mac 桌面控制消息无效');
    }
    return value;
  }

  Future<void> _readHello() async {
    if (!await _frames.moveNext()) throw StateError('Mac 桌面连接已关闭');
    final payload = await _open(_frames.current);
    if (payload.isEmpty || payload[0] != 1) {
      throw const FormatException('Mac 桌面握手格式无效');
    }
    final message = _control(payload);
    if (message['t'] == 'error') {
      throw StateError('${message['message'] ?? '无法连接 Mac 桌面'}');
    }
    if (message['t'] != 'hello') {
      throw const FormatException('Mac 桌面握手消息无效');
    }
    final w = message['width'];
    final h = message['height'];
    if (w is! num || h is! num || w <= 0 || h <= 0) {
      throw const FormatException('Mac 桌面尺寸无效');
    }
    width = w.toInt();
    height = h.toInt();
    accessibility = message['accessibility'] != false;
  }

  /// Serialize sends so AES-GCM nonces are encrypted in sequence order even
  /// when pointer and key events are queued back to back.
  void _send(Map<String, Object?> message) {
    if (_closed) return;
    _sendQueue = _sendQueue
        .then((_) async {
          if (_closed) return;
          final iv = _nonce(_sent++);
          final box = await _cipher.encrypt(
            utf8.encode(jsonEncode(message)),
            secretKey: _sendKey,
            nonce: iv,
          );
          if (_closed) return;
          final frame = Uint8List(12 + box.cipherText.length + 16);
          frame.setRange(0, 12, iv);
          frame.setRange(12, frame.length - 16, box.cipherText);
          frame.setRange(frame.length - 16, frame.length, box.mac.bytes);
          _socket.add(frame);
        })
        .catchError((Object error) {
          _pumpFailure ??= error;
          close();
        });
  }

  /// Read server frames until the session ends. The callback receives JPEG
  /// bytes; when decoding is slower than the stream, stale frames are skipped.
  Future<void> run(Future<void> Function(Uint8List jpeg) render) async {
    if (_closed) return;
    Object? failure;
    try {
      while (!_closed) {
        if (!await _frames.moveNext()) break;
        final payload = await _open(_frames.current);
        if (payload.isEmpty) continue;
        if (payload[0] == 1) {
          final message = _control(payload);
          if (message['t'] == 'error') {
            throw StateError('${message['message'] ?? 'Mac 桌面错误'}');
          }
          continue;
        }
        if (payload[0] != 2) continue;
        if (payload.length <= 13) {
          throw const FormatException('Mac 桌面画面数据无效');
        }
        final view = ByteData.sublistView(payload);
        final frameWidth = view.getUint32(5);
        final frameHeight = view.getUint32(9);
        if (frameWidth == 0 || frameHeight == 0) {
          throw const FormatException('Mac 桌面画面尺寸无效');
        }
        width = frameWidth;
        height = frameHeight;
        _latestFrame = Uint8List.sublistView(payload, 13);
        unawaited(_pump(render));
      }
    } catch (error) {
      failure = error;
    }
    if (_pumpFailure != null) failure ??= _pumpFailure;
    if (failure != null) throw failure;
    if (!_closed) throw StateError('Mac 桌面连接已断开');
  }

  Future<void> _pump(Future<void> Function(Uint8List jpeg) render) async {
    if (_decoding) return;
    _decoding = true;
    try {
      while (!_closed) {
        final jpeg = _latestFrame;
        if (jpeg == null) break;
        _latestFrame = null;
        await render(jpeg);
      }
    } catch (error) {
      _pumpFailure ??= error;
      close();
    } finally {
      _decoding = false;
    }
  }

  @override
  void pointer(int mask, int x, int y) {
    if (_closed || width == 0 || height == 0) return;
    // Flutter uses VNC's button bit layout (left, middle, right); the wire
    // protocol uses left, right, middle so the helper's CGEvent order is clear.
    final buttons = (mask & 1) | ((mask & 4) >> 1) | ((mask & 2) << 1);
    _send({
      't': 'pointer',
      'x': (x / width).clamp(0.0, 1.0),
      'y': (y / height).clamp(0.0, 1.0),
      'b': buttons,
    });
  }

  /// Wheel deltas use Flutter's sign (positive scrolls toward the content's
  /// end); the wire protocol flips them to CGEvent's wheel direction.
  void scroll(double dx, double dy, int x, int y) {
    if (_closed || width == 0 || height == 0) return;
    _send({
      't': 'scroll',
      'x': (x / width).clamp(0.0, 1.0),
      'y': (y / height).clamp(0.0, 1.0),
      'dx': -dx,
      'dy': -dy,
    });
  }

  @override
  void key(int code, bool down) {
    if (_closed) return;
    _send({'t': 'key', 'code': code & 0xffff, 'down': down});
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _latestFrame = null;
    unawaited(_frames.cancel());
    unawaited(_socket.close());
  }
}
