part of 'api.dart';

// WebSocket.connect opens a GET through its custom client. Do not follow
// redirects with a terminal ticket, even within the same origin.
final class _UpgradeClient implements HttpClient {
  _UpgradeClient(this.client);
  final HttpClient client;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await client.openUrl(method, url);
    request.followRedirects = false;
    return request;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Only WebSocket upgrades are supported');
}

/// A single PTY. Closing this session also cancels its ticket request, without
/// touching the HttpClient used for monitoring and one-shot commands.
class TerminalSession {
  TerminalSession(ServerApi api) : _api = api._fork();

  final ServerApi _api;
  final _ended = Completer<int?>();
  final _aes = AesGcm.with256bits();
  late final SecretKey _outgoing, _incoming;
  WebSocket? _socket;
  Future<void> _writes = Future.value();
  bool _started = false;
  int _sent = 0, _received = 0;
  int _columns = 80, _rows = 24;
  int? _exitCode;

  Future<int?> run({
    required int columns,
    required int rows,
    required void Function() onConnected,
    required void Function(String) onOutput,
  }) async {
    if (_started) throw StateError('请为新的终端连接创建新会话');
    if (_ended.isCompleted) return null;
    _started = true;
    resize(columns, rows);
    try {
      return await Future.any([
        _exchange(onConnected, onOutput),
        _ended.future,
      ]);
    } finally {
      close();
    }
  }

  Future<void> _connect() async {
    final ticket = await _api.call({'op': 'terminal'});
    if (_ended.isCompleted) return;
    final salt = ServerApi._decodeHex(ticket['salt']);
    Future<SecretKey> key(String direction) =>
        Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
          secretKey: SecretKey(_api._secret),
          nonce: salt,
          info: utf8.encode('api-ssh/v1/term/$direction'),
        );
    _outgoing = await key('c2s');
    _incoming = await key('s2c');
    if (_ended.isCompleted) return;

    final uri = _api
        ._endpoint('/v1/term')
        .replace(
          scheme: _api._origin.scheme == 'https' ? 'wss' : 'ws',
          queryParameters: {'s': ticket['session'] as String},
        );
    final ws = await WebSocket.connect(
      uri.toString(),
      customClient: _UpgradeClient(_api._http),
      compression: CompressionOptions.compressionOff,
      maxPayloadLength: 64 * 1024,
    );
    if (_ended.isCompleted) {
      ws.close().ignore();
      return;
    }
    _socket = ws..pingInterval = const Duration(seconds: 25);
    _send(_sizeFrame(0));
    await _writes;
  }

  Future<int?> _exchange(
    void Function() onConnected,
    void Function(String) onOutput,
  ) async {
    try {
      await _connect().timeout(const Duration(seconds: 25));
    } on TimeoutException {
      throw TimeoutException('终端连接超时');
    } on WebSocketException catch (e) {
      // The SDK's message can contain the URL, including the one-time ticket.
      final code = e.httpStatusCode;
      throw StateError(switch (code) {
        410 => '终端票据已过期，请重新连接',
        429 => '终端连接过多，请稍后重试',
        _ => '终端 WebSocket 握手失败${code == null ? '' : '（HTTP $code）'}',
      });
    } on StateError {
      rethrow;
    } catch (_) {
      throw StateError('无法连接终端，请检查网络和服务配置');
    }
    if (_ended.isCompleted) return null;
    final ws = _socket!;
    onConnected();
    // PTY reads can split a single multibyte character between frames.
    const decoder = Utf8Decoder(allowMalformed: true);
    await for (final text in _frames(ws).transform(decoder)) {
      if (!_ended.isCompleted) onOutput(text);
    }
    return _exitCode;
  }

  static Uint8List _nonce(int sequence) =>
      (ByteData(12)..setUint64(4, sequence)).buffer.asUint8List();

  Future<List<int>> _openFrame(Object? frame) async {
    if (frame is! List<int> || frame.length < 29) {
      throw const FormatException('终端帧无效');
    }
    final box = SecretBox.fromConcatenation(
      frame,
      nonceLength: 12,
      macLength: 16,
      copy: false,
    );
    final expected = _nonce(_received++);
    for (var i = 0; i < expected.length; ++i) {
      if (box.nonce[i] != expected[i]) {
        throw const FormatException('终端帧序号错误');
      }
    }
    return _aes.decrypt(box, secretKey: _incoming);
  }

  Stream<List<int>> _frames(WebSocket socket) async* {
    var exited = false;
    await for (final frame in socket) {
      // Let the socket complete its close handshake, even on invalid frames.
      // Cancelling the stream early can leave the underlying TCP socket open.
      if (exited || _ended.isCompleted) continue;
      try {
        final plain = await _openFrame(frame);
        if (_ended.isCompleted) continue;
        switch (plain.first) {
          case 1:
            yield plain.sublist(1);
          case 2 when plain.length == 5:
            final code = ByteData.sublistView(Uint8List.fromList(plain))
                .getInt32(1);
            _exitCode = code == -1 ? null : code;
            exited = true;
            _closeSocket();
          case 3:
            throw StateError(
              utf8.decode(plain.sublist(1), allowMalformed: true),
            );
          default:
            throw const FormatException('终端消息格式错误');
        }
      } catch (error, stack) {
        if (!_ended.isCompleted) _ended.completeError(error, stack);
      }
    }
    if (!exited && !_ended.isCompleted) throw StateError('终端连接中断');
  }

  // Serialize encryption, including the initial hello, so that asynchronous
  // writes cannot reorder the nonces expected by the server.
  void _send(List<int> bytes) {
    final ws = _socket;
    if (ws == null || _ended.isCompleted) return;
    _writes = _writes
        .then((_) async {
          if (_socket == null || _ended.isCompleted) return;
          final box = await _aes.encrypt(
            bytes,
            secretKey: _outgoing,
            nonce: _nonce(_sent++),
          );
          if (_socket != null && !_ended.isCompleted) {
            ws.add(box.concatenation());
          }
        })
        .catchError((Object _) {
          if (!_ended.isCompleted) _ended.completeError(StateError('终端发送失败'));
        });
  }

  void input(String data) {
    if (_socket == null) return;
    final bytes = utf8.encode(data);
    for (var i = 0; i < bytes.length; i += 8192) {
      _send([1, ...bytes.sublist(i, min(i + 8192, bytes.length))]);
    }
  }

  Uint8List _sizeFrame(int type) =>
      (ByteData(5)
            ..setUint8(0, type)
            ..setUint16(1, _columns)
            ..setUint16(3, _rows))
          .buffer
          .asUint8List();

  void resize(int columns, int rows) {
    _columns = columns.clamp(1, 65535);
    _rows = rows.clamp(1, 65535);
    if (_socket != null) _send(_sizeFrame(2));
  }

  void _closeSocket() {
    _socket?.pingInterval = null;
    _socket?.close().ignore();
    _socket = null;
  }

  void close() {
    if (!_ended.isCompleted) _ended.complete(null);
    _closeSocket();
    _api.close();
  }
}
