import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

part 'terminal_session.dart';

Uri serverUri(String address) {
  final uri = Uri.parse(address.trim());
  if (uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !(uri.scheme == 'https' ||
          (uri.scheme == 'http' &&
              ['localhost', '127.0.0.1', '::1'].contains(uri.host)))) {
    throw const FormatException('请输入 HTTPS 地址，HTTP 仅支持本机回环地址');
  }
  return Uri.parse(uri.toString().replaceFirst(RegExp(r'/+$'), ''));
}

void validateServerSecret(String value) {
  if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value)) {
    throw const FormatException('连接密钥必须是 64 位十六进制字符');
  }
}

// Uses the same challenge and encrypted frames as the desktop client.
class ServerApi {
  ServerApi(
    String address,
    String secret, {
    bool allowInvalidCertificate = false,
  }) : this._(
         serverUri(address),
         _decodeHex(secret.trim()),
         allowInvalidCertificate,
       );

  ServerApi._(this._origin, this._secret, this._allowInvalidCertificate) {
    if (ignoresCertificate) {
      _http.badCertificateCallback = (_, host, port) =>
          host == _origin.host && port == _origin.port;
    }
  }

  final Uri _origin;
  final List<int> _secret;
  final bool _allowInvalidCertificate;
  bool get ignoresCertificate =>
      _allowInvalidCertificate && _origin.scheme == 'https';
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 12);

  // Cancellable streams need their own connections with the same TLS policy.
  ServerApi _fork() => ServerApi._(_origin, _secret, _allowInvalidCertificate);

  TerminalSession openTerminal() => TerminalSession(this);

  Uri _endpoint(String path) => Uri.parse('$_origin$path');

  static List<int> _decodeHex(String value) {
    validateServerSecret(value);
    return [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ];
  }

  Future<Map<String, dynamic>> _request(
    String path, {
    Map<String, Object?>? body,
  }) async {
    final request = await _http.postUrl(_endpoint(path));
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    if (body != null) request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    final bytes = await response.fold<BytesBuilder>(
      BytesBuilder(),
      (buffer, part) => buffer..add(part),
    );
    final text = utf8.decode(bytes.takeBytes(), allowMalformed: true);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        'HTTP ${response.statusCode}${text.isEmpty ? '' : '：$text'}',
      );
    }
    if (text.isEmpty) return <String, dynamic>{};
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<dynamic> call(Map<String, Object?> operation) =>
      _call(operation).timeout(const Duration(seconds: 45));

  Future<dynamic> _call(Map<String, Object?> operation) async {
    var stage = 'TLS 握手 / 请求挑战';
    try {
      final offer = await _request('/v1/challenge');
      final challenge = offer['challenge'] as String?;
      if (challenge == null || challenge.isEmpty) {
        throw const FormatException('服务端没有返回认证挑战');
      }
      final requestKey = await _derive(challenge, 'request');
      final responseKey = await _derive(challenge, 'response');
      final iv = List<int>.generate(12, (_) => Random.secure().nextInt(256));
      final requestBox = await AesGcm.with256bits().encrypt(
        utf8.encode(jsonEncode(operation)),
        secretKey: requestKey,
        nonce: iv,
      );
      final requestData = [...requestBox.cipherText, ...requestBox.mac.bytes];
      stage = '提交加密请求';
      final reply = await _request(
        '/v1/call',
        body: {
          'challenge': challenge,
          'iv': base64Encode(iv),
          'data': base64Encode(requestData),
        },
      );
      if (reply['challenge'] != challenge) {
        throw const FormatException('服务端响应挑战不匹配');
      }
      final sealed = base64Decode(reply['data'] as String);
      if (sealed.length < 16) throw const FormatException('服务端密文格式无效');
      final responseBox = SecretBox(
        sealed.sublist(0, sealed.length - 16),
        nonce: base64Decode(reply['iv'] as String),
        mac: Mac(sealed.sublist(sealed.length - 16)),
      );
      final plain = await AesGcm.with256bits().decrypt(
        responseBox,
        secretKey: responseKey,
      );
      final result = jsonDecode(utf8.decode(plain));
      if (result is Map<String, dynamic> && result.containsKey('error')) {
        throw StateError(result['error'].toString());
      }
      if (result is Map<String, dynamic> && result.containsKey('ok')) {
        return result['ok'];
      }
      throw const FormatException('服务端响应缺少业务结果');
    } on HandshakeException catch (error) {
      throw StateError(
        '连接阶段：$stage\n目标：${_origin.host}:${_origin.port}\nHTTPS 证书校验失败：${error.message}',
      );
    } on SocketException catch (error) {
      final osError = error.osError;
      throw StateError(
        '连接阶段：$stage\n目标：${error.address?.address ?? _origin.host}:${error.port ?? _origin.port}\n'
        'SocketException：${osError?.message ?? error.message}'
        '${osError == null ? '' : '（errno ${osError.errorCode}）'}',
      );
    }
  }

  Future<SecretKey> _derive(String challenge, String direction) =>
      Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(_secret),
        nonce: utf8.encode(challenge),
        info: utf8.encode('api-ssh/v1/$direction'),
      );

  void close() => _http.close(force: true);
}

typedef _Json = Map<String, dynamic>;

// A separate connection lets Stop interrupt a stalled stream without closing
// concurrent file operations or the server session.
class PlaygroundStream {
  PlaygroundStream(ServerApi api) : api = api._fork();
  final ServerApi api;
  bool stopped = false;
  void close() {
    stopped = true;
    api.close();
  }

  Future<Map<String, dynamic>> read(
    Map<String, dynamic> body,
    void Function(Map<String, dynamic>) update,
  ) async {
    final challenge =
        (await api._request('/v1/challenge'))['challenge'] as String;
    final cipher = AesGcm.with256bits();
    final box = await cipher.encrypt(
      utf8.encode(jsonEncode(body)),
      secretKey: await api._derive(challenge, 'request'),
    );
    final key = await api._derive(challenge, 'response');
    final req = await api._http.postUrl(api._endpoint('/v1/playground'));
    req.followRedirects = false;
    req.headers.contentType = ContentType.json;
    req.add(
      utf8.encode(
        jsonEncode({
          'challenge': challenge,
          'iv': base64Encode(box.nonce),
          'data': base64Encode([...box.cipherText, ...box.mac.bytes]),
        }),
      ),
    );
    final res = await req.close();
    if (res.statusCode != 200) {
      throw HttpException('Playground 请求失败（HTTP ${res.statusCode}）');
    }
    var sequence = 0;
    _Json? done;
    await for (final line
        in res
            .timeout(const Duration(minutes: 2))
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line.isEmpty) continue;
      final frame = jsonDecode(line);
      final nonce = ByteData(12)..setUint64(4, sequence++);
      if (done != null ||
          frame['challenge'] != challenge ||
          frame['iv'] != base64Encode(nonce.buffer.asUint8List())) {
        throw const FormatException('回复帧序号或认证标识错误');
      }
      final bytes = base64Decode(frame['data']);
      if (bytes.length < 16) throw const FormatException("回复帧密文长度错误");
      final plain = await cipher.decrypt(
        SecretBox(
          bytes.sublist(0, bytes.length - 16),
          nonce: nonce.buffer.asUint8List(),
          mac: Mac(bytes.sublist(bytes.length - 16)),
        ),
        secretKey: key,
      );
      final event = jsonDecode(utf8.decode(plain)) as _Json;
      if (event['type'] == 'error') {
        throw StateError(event['message'] ?? '模型调用失败');
      }
      update(event);
      if (event['type'] == 'done') done = event;
    }
    if (done == null || done['text'] is! String) {
      throw const FormatException('回复传输中断');
    }
    return done;
  }
}
