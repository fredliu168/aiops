part of 'main.dart';

// Keep the original public names usable by existing Mac clients.
typedef MacDesktopClient = NativeDesktopClient;
typedef MacDesktopSettings = NativeDesktopSettings;

/// Client-selected capture geometry for one native desktop session.
///
/// [width] and [height] are maximum pixel limits; the server scales the display
/// to fit inside them while preserving its aspect ratio. Zero means no limit on
/// that axis, so `NativeDesktopSettings(width: 0, height: 0)` requests the display's
/// native resolution. [fps] is the maximum number of frames per second.
class NativeDesktopSettings {
  const NativeDesktopSettings({
    this.width = 1440,
    this.height = 0,
    this.fps = 8,
  });

  final int width;
  final int height;
  final int fps;

  bool get valid =>
      (width == 0 || (width >= 320 && width <= 7680)) &&
      (height == 0 || (height >= 240 && height <= 4320)) &&
      fps >= 1 &&
      fps <= 144;

  String encode() => '$width:$height:$fps';

  static NativeDesktopSettings? decode(String? value) {
    if (value == null) return null;
    final parts = value.split(':');
    if (parts.length != 3) return null;
    final width = int.tryParse(parts[0]);
    final height = int.tryParse(parts[1]);
    final fps = int.tryParse(parts[2]);
    if (width == null || height == null || fps == null) return null;
    final settings = NativeDesktopSettings(
      width: width,
      height: height,
      fps: fps,
    );
    return settings.valid ? settings : null;
  }

  @override
  bool operator ==(Object other) =>
      other is NativeDesktopSettings &&
      other.width == width &&
      other.height == height &&
      other.fps == fps;

  @override
  int get hashCode => Object.hash(width, height, fps);
}

/// Linux and Mac can negotiate H.264. All native desktops support JPEG.
/// Only the Mac helper supports the Finder file clipboard.
class NativeDesktopClient implements DesktopTransport {
  NativeDesktopClient._(
    this._platform,
    this._socket,
    this._frames,
    this._sendKey,
    this._receiveKey,
    this._decoder,
  );

  final DesktopProtocol _platform;
  bool get _mac => _platform == DesktopProtocol.mac;
  final WebSocket _socket;
  final StreamIterator<dynamic> _frames;
  final SecretKey _sendKey;
  final SecretKey _receiveKey;
  H264Decoder? _decoder;
  final _cipher = AesGcm.with256bits();
  final traffic = DesktopTraffic();
  int _sent = 0;
  int _received = 0;
  int _videoPackets = 0;
  bool _closed = false;
  bool _decoding = false;
  Uint8List? _latestFrame;
  Object? _pumpFailure;
  Future<void> _sendQueue = Future.value();
  int width = 0;
  int height = 0;
  bool accessibility = true;
  bool fileClipboard = false;
  bool textPaste = false;
  bool localCursor = false;
  int _buttons = 0;
  Map<String, Object?>? _queuedHover;
  int _clipId = 0;
  bool _transferring = false;
  Completer<Map<String, dynamic>>? _clipReply;
  ValueChanged<String>? _clipStatus;

  /// Whether frames are decoded by the native H.264 texture decoder.
  bool get usesH264 => _decoder != null;
  int? get textureId => _decoder?.textureId;

  static Future<void> _disposeDecoder(H264Decoder? decoder) async {
    if (decoder == null) return;
    try {
      await decoder.dispose();
    } catch (_) {
      // The session is already gone; there is nothing else to release.
    }
  }

  /// Connect through the server and wait for the capture helper's hello.
  ///
  /// Throws [StateError] carrying the server's permission guidance when the
  /// desktop is locked or capture permission is unavailable.
  static Future<NativeDesktopClient> connect(
    ServerApi api, {
    NativeDesktopSettings settings = const NativeDesktopSettings(),
    bool allowH264 = true,
    DesktopProtocol platform = DesktopProtocol.mac,
  }) async {
    if (!settings.valid) throw StateError('分辨率或刷新率超出范围');
    H264Decoder? decoder;
    if (!platform.native) throw ArgumentError.value(platform);
    final windows = platform == DesktopProtocol.windows;
    final operation = '${platform.name}desktop';
    final protocol = '$operation.aesgcm.v1';
    final route = '${platform.name}-desktop';
    if (allowH264 && !windows) {
      try {
        decoder = await H264Decoder.create();
      } catch (_) {
        // This platform build has no native H.264 decoder. Keep the JPEG
        // path instead of failing the connection.
        decoder = null;
      }
    }
    try {
      final request = {
        'op': operation,
        'width': settings.width,
        'height': settings.height,
        'fps': settings.fps,
        'local_cursor': true,
        if (decoder != null) 'codec': 'h264',
      };
      dynamic result;
      try {
        result = await api.call(request);
      } on StateError catch (error) {
        // A server from before these settings existed rejects the extra
        // fields with the generic operation error. Fall back to its default
        // capture size (and its JPEG-only transport).
        if (error.message != '请求格式无效') rethrow;
        if (platform != DesktopProtocol.mac) {
          throw StateError('请连接支持原生 ${platform.label} 桌面的星巡服务端');
        }
        result = await api.call({'op': 'macdesktop'});
      }
      if (result is! Map || result['session'] is! String) {
        throw StateError('服务器返回了无效的远程桌面票据');
      }
      if (platform != DesktopProtocol.mac &&
          (result['protocol'] != protocol ||
              !_supportedCodec(result['codec'], decoder))) {
        throw StateError('${platform.label} 桌面票据协议无效');
      }
      // A server that does not know the codec field silently ignores it and
      // keeps sending JPEG; only claim H.264 when the ticket confirms it.
      if (decoder != null && result['codec'] != 'h264') {
        await _disposeDecoder(decoder);
        decoder = null;
      }
      final session = result['session'] as String;
      final salt = ServerApi._decodeHex(session);
      Future<SecretKey> derive(String direction) =>
          Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
            secretKey: SecretKey(api._secret),
            nonce: salt,
            info: utf8.encode('api-ssh/v1/$route/$direction'),
          );
      final keys = await Future.wait([derive('c2s'), derive('s2c')]);
      final endpoint = api._endpoint('/v1/$route');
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
      if (platform != DesktopProtocol.mac && ws.protocol != protocol) {
        await ws.close();
        throw StateError('${platform.label} 桌面连接协议无效');
      }
      // A static desktop may send no new pictures. Use WebSocket liveness
      // rather than frame frequency to detect a lost network connection.
      ws.pingInterval = const Duration(seconds: 15);
      final client = NativeDesktopClient._(
        platform,
        ws,
        StreamIterator<dynamic>(ws),
        keys[0],
        keys[1],
        decoder,
      );
      decoder = null;
      try {
        await client._readHello().timeout(const Duration(seconds: 25));
        return client;
      } catch (_) {
        client.close();
        rethrow;
      }
    } finally {
      await _disposeDecoder(decoder);
    }
  }

  Uint8List _nonce(int sequence) =>
      (ByteData(12)..setUint64(4, sequence)).buffer.asUint8List();

  Future<Uint8List> _open(dynamic frame) async {
    if (frame is! List<int> || frame.length < 28) {
      throw const FormatException('远程桌面帧格式无效');
    }
    traffic.record(received: frame.length);
    final data = frame is Uint8List ? frame : Uint8List.fromList(frame);
    final iv = _nonce(_received++);
    for (var i = 0; i < 12; i++) {
      if (data[i] != iv[i]) throw const FormatException('远程桌面帧序号无效');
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
      throw const FormatException('远程桌面控制消息无效');
    }
    return value;
  }

  static bool _supportedCodec(Object? codec, H264Decoder? decoder) =>
      codec == 'jpeg' || (codec == 'h264' && decoder != null);

  Future<void> _readHello() async {
    if (!await _frames.moveNext()) throw StateError('远程桌面连接已关闭');
    final payload = await _open(_frames.current);
    if (payload.isEmpty || payload[0] != 1) {
      throw const FormatException('远程桌面握手格式无效');
    }
    final message = _control(payload);
    if (message['t'] == 'error') {
      throw StateError('${message['message'] ?? '无法连接远程桌面'}');
    }
    if (message['t'] != 'hello') {
      throw const FormatException('远程桌面握手消息无效');
    }
    if (!_mac &&
        (message['platform'] != _platform.name ||
            !_supportedCodec(message['codec'], _decoder))) {
      throw FormatException('${_platform.label} 桌面握手协议无效');
    }
    final w = message['width'];
    final h = message['height'];
    if (w is! num || h is! num || w <= 0 || h <= 0) {
      throw const FormatException('远程桌面尺寸无效');
    }
    width = w.toInt();
    height = h.toInt();
    accessibility = message['accessibility'] != false;
    localCursor = message['localCursor'] == true && (accessibility || !_mac);
    fileClipboard = _mac && message['fileClipboard'] == true && accessibility;
    textPaste =
        _platform == DesktopProtocol.linux &&
        message['textPaste'] == true &&
        accessibility;
    if (_decoder != null && message['codec'] != 'h264') {
      // The server could not create its H.264 encoder (or is an older
      // helper) and is about to send JPEG. Release the texture decoder.
      final decoder = _decoder;
      _decoder = null;
      await _disposeDecoder(decoder);
    }
  }

  /// Read local text only for an explicit paste into this Linux session.
  Future<void> pasteText({
    bool shift = false,
    bool Function()? stillFocused,
  }) async {
    if (_closed || !textPaste) return;
    _queuedHover = null;
    // Reserve the input sequence before awaiting the platform clipboard, so
    // typing immediately after a paste cannot overtake the text.
    _sendQueue = _sendQueue
        .then((_) async {
          if (_closed || stillFocused?.call() == false) return;
          String? text;
          try {
            text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
          } catch (_) {
            _clipStatus?.call('无法读取本机剪贴板');
            return;
          }
          if (_closed || stillFocused?.call() == false) return;
          if (text == null || text.isEmpty || text.contains('\x00')) {
            _clipStatus?.call('请先在本机复制文字');
            return;
          }
          if (text.length > 65536 || utf8.encode(text).length > 65536) {
            _clipStatus?.call('单次粘贴文字上限为 64 KiB');
            return;
          }
          await _write({'t': 'paste', 'text': text, 'shift': shift});
        })
        .catchError(_sendFailed);
    await _sendQueue;
  }

  /// Serialize sends so AES-GCM nonces are encrypted in sequence order even
  /// when pointer and key events are queued back to back.
  void _send(Map<String, Object?> message) {
    if (_closed) return;
    // Only consecutive unsent hover events can replace one another. A
    // button transition, drag, key or wheel event freezes the preceding point.
    final hover =
        message['t'] == 'pointer' && message['b'] == 0 && _buttons == 0;
    if (message['t'] == 'pointer') _buttons = message['b'] as int;
    final previous = _queuedHover;
    if (hover && previous != null) {
      previous.addAll(message);
      return;
    }
    _queuedHover = hover ? message : null;
    _sendQueue = _sendQueue
        .then((_) async {
          if (_closed) return;
          if (identical(_queuedHover, message)) _queuedHover = null;
          await _write(message);
        })
        .catchError(_sendFailed);
  }

  void _sendFailed(Object error) {
    _pumpFailure ??= error;
    close();
  }

  Future<void> _write(Map<String, Object?> message) async {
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
    traffic.record(sent: frame.length);
  }

  /// Read server frames until the session ends. [render] receives JPEG
  /// bytes; when decoding is slower than the stream, stale frames are skipped.
  /// H.264 access units are decoded directly into the native texture instead.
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
          if (message['t'] == 'fileClipboard' && message['id'] == _clipId) {
            final pending = _clipReply;
            if (pending != null && !pending.isCompleted) {
              pending.complete(message);
            }
          }
          if (message['t'] == 'error') {
            throw StateError('${message['message'] ?? '远程桌面错误'}');
          }
          continue;
        }
        if (payload[0] != 2 && payload[0] != 4) continue;
        if (payload.length <= 13) {
          throw const FormatException('远程桌面画面数据无效');
        }
        final view = ByteData.sublistView(payload);
        final frameWidth = view.getUint32(5);
        final frameHeight = view.getUint32(9);
        if (frameWidth == 0 || frameHeight == 0) {
          throw const FormatException('远程桌面画面尺寸无效');
        }
        width = frameWidth;
        height = frameHeight;
        if (payload[0] == 4) {
          final decoder = _decoder;
          if (decoder == null) {
            throw const FormatException('远程桌面画面编码不一致');
          }
          _videoPackets++;
          decoder.decode(
            Uint8List.sublistView(payload, 13),
            onKeyFrameNeeded: _requestKeyFrame,
          );
          continue;
        }
        _latestFrame = Uint8List.sublistView(payload, 13);
        unawaited(_pump(render));
      }
    } catch (error) {
      failure = error;
    }
    if (_pumpFailure != null) failure ??= _pumpFailure;
    if (failure != null) throw failure;
    if (!_closed) throw StateError('远程桌面连接已断开');
  }

  /// Ask the server for an IDR frame after the decoder dropped delta frames.
  void _requestKeyFrame() {
    if (_closed || _decoder == null) return;
    _send({'t': 'keyframe'});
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

  double _position(int pixel, int size) {
    // Win32 and X11 absolute coordinates include both endpoints.
    final span = _mac ? size : max(1, size - 1);
    return (pixel / span).clamp(0.0, 1.0);
  }

  @override
  void pointer(int mask, int x, int y) {
    if (_closed || width == 0 || height == 0) return;
    // Flutter uses VNC's button bit layout (left, middle, right); the wire
    // protocol uses left, right, middle on every platform.
    final buttons = (mask & 1) | ((mask & 4) >> 1) | ((mask & 2) << 1);
    _send({
      't': 'pointer',
      'x': _position(x, width),
      'y': _position(y, height),
      'b': buttons,
    });
  }

  /// Wheel deltas use Flutter's sign (positive scrolls toward the content's
  /// end); the wire protocol flips them to left/up positive.
  void scroll(double dx, double dy, int x, int y) {
    if (_closed || width == 0 || height == 0) return;
    _send({
      't': 'scroll',
      'x': _position(x, width),
      'y': _position(y, height),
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
    traffic.dispose();
    _clipStatus = null;
    final pending = _clipReply;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('远程桌面已断开'));
    }
    _latestFrame = null;
    final decoder = _decoder;
    _decoder = null;
    if (decoder != null) unawaited(_disposeDecoder(decoder));
    unawaited(_frames.cancel());
    unawaited(_socket.close());
  }
}
