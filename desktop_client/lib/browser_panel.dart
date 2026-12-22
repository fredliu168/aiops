part of 'main.dart';

/// Each browser connection owns one direct-tcpip channel on an existing session.
abstract interface class SshBrowserTransport {
  Future<ssh.SSHSocket> openBrowserChannel(String host, int port);
}

/// Single-use tickets shared by browser windows on the same API connection.
class BrowserProxyTickets {
  BrowserProxyTickets(this.api, {Duration Function()? clock})
    : _clock = clock ?? (Stopwatch()..start()).elapsedGetter;
  final ServerApi api;
  final Duration Function() _clock;
  final _sessions = <String>[];
  Duration _expires = Duration.zero;
  Future<void>? _pending;
  bool _legacy = false;
  static final _pools = Expando<BrowserProxyTickets>();
  static BrowserProxyTickets forApi(ServerApi api) =>
      _pools[api] ??= BrowserProxyTickets(api);

  Future<void> warm() async {
    if (api is SshBrowserTransport) return;
    if (_clock() < _expires && _sessions.length > 4) return;
    try {
      await _refill();
    } catch (_) {
      /* A real request reports failures. */
    }
  }

  Future<void> _refill() {
    if (_legacy) return Future.value();
    return _pending ??= _fetch().whenComplete(() => _pending = null);
  }

  Future<void> _fetch() async {
    final started = _clock();
    dynamic result;
    try {
      result = await api.call({'op': 'browserproxytickets', 'count': 16});
    } on StateError catch (error) {
      // Only an old server's explicit unknown-operation response permits v1.
      if (error.message != '请求格式无效') rethrow;
      _legacy = true;
      return;
    }
    if (result is! Map ||
        result['protocol'] != 'tcp.aesgcm.v2' ||
        result['ttl_seconds'] != 30 ||
        result['sessions'] is! List) {
      throw StateError('代理批量票据响应无效');
    }
    final sessions = result['sessions'] as List;
    if (sessions.length != 16 ||
        sessions.any(
          (s) => s is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(s),
        ) ||
        sessions.toSet().length != sessions.length) {
      throw StateError('代理批量票据响应无效');
    }
    // Measure from request start, reserving five seconds for WS establishment.
    final expires = started + const Duration(seconds: 25);
    if (_clock() >= expires) throw StateError('代理票据申请超时');
    if (_clock() >= _expires) _sessions.clear();
    // Keep a single expiry for the pool; older unused tickets expire first.
    _expires = _sessions.isEmpty ? expires : _expires;
    _sessions.addAll(sessions.cast<String>());
  }

  Future<({String session, String protocol})> take(
    String host,
    int port,
  ) async {
    while (!_legacy) {
      if (_clock() >= _expires) _sessions.clear();
      if (_sessions.isNotEmpty) {
        final session = _sessions.removeLast();
        if (_sessions.length == 4) unawaited(warm());
        return (session: session, protocol: 'tcp.aesgcm.v2');
      }
      await _refill();
    }
    final result = await api.call({
      'op': 'browserproxy',
      'host': host,
      'port': port,
    });
    return (session: result['session'] as String, protocol: 'tcp.aesgcm.v1');
  }
}

extension on Stopwatch {
  Duration elapsedGetter() => elapsed;
}

/// Authenticated loopback proxy. WebKit uses SOCKS5, WebView2 uses HTTP.
/// Both send destination names and TCP traffic through the same remote tunnel.
class BrowserProxyServer {
  BrowserProxyServer(this.api, {this.onError, this.traffic});
  final ServerApi api;
  final void Function(String)? onError;
  // Only the dedicated RDP/VNC tunnel owns a desktop traffic meter.
  final DesktopTraffic? traffic;
  static String _randomToken() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  final String password = _randomToken();
  final String realm = 'Xingxun-${_randomToken()}';
  ServerSocket? _listener;
  final _clients = <Socket>{};
  final _tunnels = <WebSocket>{};
  final _sshChannels = <ssh.SSHSocket>{};
  bool _closed = false;
  int get port => _listener!.port;
  Future<void> start({bool http = false}) async {
    _listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await _listener!.close();
      return;
    }
    _listener!.listen((socket) {
      _clients.add(socket);
      unawaited(_handle(socket, http: http));
    });
  }

  Future<void> _listenForMapping(int local, int remote) async {
    final listener = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      local,
    );
    if (_closed) {
      await listener.close();
      return;
    }
    _listener = listener;
    listener.listen((client) {
      _clients.add(client);
      unawaited(_handle(client, directHost: '127.0.0.1', directPort: remote));
    });
  }

  Future<void> ensureLoopback(String host, int port) async {
    if (![
      '127.0.0.1',
      'localhost',
      '::1',
      '[::1]',
    ].contains(host.toLowerCase())) {
      return;
    }
    if (_closed) throw StateError('浏览器代理已关闭');
    await _BrowserLoopbackBinding.acquire(this, port);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    traffic?.dispose();
    await _BrowserLoopbackBinding.release(this);
    await _listener?.close();
    for (final client in _clients.toList()) {
      client.destroy();
    }
    for (final tunnel in _tunnels.toList()) {
      unawaited(tunnel.close());
    }
    for (final channel in _sshChannels) {
      channel.destroy();
    }
    _sshChannels.clear();
  }

  Future<ssh.SSHSocket> _openSshChannel(
    SshBrowserTransport transport,
    String host,
    int port,
  ) async {
    if (port < 1 ||
        port > 65535 ||
        !RegExp(r'^[0-9A-Za-z._:-]+$').hasMatch(host)) {
      throw const FormatException('无效的 SSH 转发目标');
    }
    final pending = transport.openBrowserChannel(host, port);
    try {
      return await pending.timeout(const Duration(seconds: 20));
    } on TimeoutException {
      // Cancelling a pending open must not close the shared SSH connection.
      pending.then((channel) => channel.destroy()).ignore();
      throw TimeoutException('SSH 转发超时');
    } on ssh.SSHChannelOpenError catch (error) {
      if (error.code == 1) {
        throw StateError('SSH 服务器拒绝端口转发，请确认当前账号有权访问该目标');
      }
      throw StateError('SSH 服务器无法连接目标，${error.description}');
    }
  }

  Future<void> _handle(
    Socket client, {
    bool http = false,
    String? directHost,
    int? directPort,
  }) async {
    final reader = _BrowserSocketReader(client);
    WebSocket? tunnel;
    bool granted = false;
    String? target;
    Future<void> writeLocal(List<int> bytes) async {
      try {
        client.add(bytes);
        await client.flush();
      } on SocketException {
        throw const _BrowserClientDisconnected();
      }
    }

    try {
      try {
        client.setOption(SocketOption.tcpNoDelay, true);
      } on SocketException {
        throw const _BrowserClientDisconnected();
      }
      final String host;
      final int targetPort;
      _BrowserHttpRequest? request;
      if (directHost != null && directPort != null) {
        host = directHost;
        targetPort = directPort;
      } else if (http) {
        try {
          request = await _BrowserHttpRequest.read(
            reader,
            password,
          ).timeout(const Duration(seconds: 30));
        } on TimeoutException {
          // An unused preconnection hasn't contacted the server.
          return;
        } on FormatException {
          await writeLocal(_httpError('400 Bad Request'));
          return;
        }
        if (request == null) {
          await writeLocal(
            _httpError(
              '407 Proxy Authentication Required',
              challenge: 'Proxy-Authenticate: Basic realm="$realm"\r\n',
            ),
          );
          return;
        }
        host = request.host;
        targetPort = request.port;
      } else {
        final hello = await reader.take(2);
        if (hello[0] != 5) throw StateError('SOCKS 版本错误');
        final methods = await reader.take(hello[1]);
        if (!methods.contains(2)) {
          await writeLocal([5, 255]);
          return;
        }
        await writeLocal([5, 2]);
        final auth = await reader.take(2);
        final user = utf8.decode(await reader.take(auth[1]));
        final length = (await reader.take(1))[0];
        final pass = utf8.decode(await reader.take(length));
        if (auth[0] != 1 || user != 'browser' || pass != password) {
          await writeLocal([1, 1]);
          return;
        }
        await writeLocal([1, 0]);
        final command = await reader.take(4);
        if (command[0] != 5 || command[1] != 1 || command[2] != 0) {
          throw StateError('仅支持 TCP 代理');
        }
        switch (command[3]) {
          case 1:
            host = (await reader.take(4)).join('.');
          case 3:
            host = utf8.decode(await reader.take((await reader.take(1))[0]));
          case 4:
            host = InternetAddress.fromRawAddress(
              Uint8List.fromList(await reader.take(16)),
            ).address;
          default:
            throw StateError('地址格式错误');
        }
        final portBytes = await reader.take(2);
        targetPort = (portBytes[0] << 8) | portBytes[1];
      }
      target = host.contains(':') ? '[$host]:$targetPort' : '$host:$targetPort';
      // Acknowledge the proxy request only after the remote TCP connection
      // succeeds. Both transports use the same HTTP framing and credentials.
      Future<void> relay(
        Future<void> Function(List<int>) send,
        Future<void> Function() download,
      ) async {
        if (request != null && request.connect) {
          await writeLocal(
            ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'),
          );
        } else if (request == null && directHost == null) {
          await writeLocal([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
        }
        granted = true;
        Future<void> upload() async {
          if (request != null && !request.connect) {
            await request.sendRequest(reader, send);
            // Only the first request was authenticated and rewritten. Never
            // forward a pipelined request or its credentials to this origin.
            while (await reader.next() != null) {}
            return;
          }
          while (true) {
            final bytes = await reader.next();
            if (bytes == null) break;
            await send(bytes);
          }
        }

        await Future.any([upload(), download()]);
      }

      if (_closed) return;
      if (api case final SshBrowserTransport transport) {
        final channel = await _openSshChannel(transport, host, targetPort);
        if (_closed) {
          channel.destroy();
          return;
        }
        _sshChannels.add(channel);
        try {
          await relay(
            // Only write to this channel. SSHForwardChannel.flush() flushes
            // the shared transport and can race with other SSH packets.
            (bytes) => channel.sink.addStream(Stream.value(bytes)),
            () async {
              await for (final bytes in channel.stream) {
                await writeLocal(bytes);
              }
            },
          );
        } finally {
          if (_sshChannels.remove(channel)) channel.destroy();
        }
        return;
      }

      final ticket = await BrowserProxyTickets.forApi(api)
          .take(host, targetPort);
      final session = ticket.session;
      final salt = ServerApi._decodeHex(session);
      Future<SecretKey> derive(String direction) =>
          Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
            secretKey: SecretKey(api._secret),
            nonce: salt,
            info: utf8.encode('api-ssh/v1/proxy/$direction'),
          );
      final keys = await Future.wait([derive('c2s'), derive('s2c')]);
      if (_closed) return;
      final origin = api._endpoint('/v1/browser-proxy');
      final ws = await WebSocket.connect(
        origin
            .replace(
              scheme: origin.scheme == 'https' ? 'wss' : 'ws',
              queryParameters: {'s': session},
            )
            .toString(),
        protocols: [ticket.protocol],
        headers: {'Origin': origin.origin},
        customClient: api._http,
      ).timeout(const Duration(seconds: 20));
      tunnel = ws;
      _tunnels.add(ws);
      if (_closed) return;
      final frames = StreamIterator<dynamic>(ws);
      final aes = AesGcm.with256bits();
      var sent = 0, received = 0;
      Uint8List nonce(int seq) =>
          (ByteData(12)..setUint64(4, seq)).buffer.asUint8List();
      Future<List<int>> decode(dynamic frame) async {
        if (frame is! List<int> || frame.length < 28) {
          throw StateError('代理帧格式无效');
        }
        traffic?.record(received: frame.length);
        final iv = nonce(received++);
        for (var i = 0; i < 12; i++) {
          if (iv[i] != frame[i]) throw StateError('代理帧序号无效');
        }
        final data = frame is Uint8List ? frame : Uint8List.fromList(frame);
        return aes.decrypt(
          SecretBox(
            Uint8List.sublistView(data, 12, data.length - 16),
            nonce: iv,
            mac: Mac(Uint8List.sublistView(data, data.length - 16)),
          ),
          secretKey: keys[1],
        );
      }

      Future<void> send(List<int> bytes) async {
        final iv = nonce(sent++);
        final sealed = await aes.encrypt(bytes, secretKey: keys[0], nonce: iv);
        final frame = Uint8List(12 + sealed.cipherText.length + 16);
        frame.setRange(0, 12, iv);
        frame.setRange(12, frame.length - 16, sealed.cipherText);
        frame.setRange(frame.length - 16, frame.length, sealed.mac.bytes);
        ws.add(frame);
        traffic?.record(sent: frame.length);
      }

      if (ticket.protocol == 'tcp.aesgcm.v2') {
        await send(utf8.encode(jsonEncode({'host': host, 'port': targetPort})));
      }

      if (!await frames.moveNext().timeout(const Duration(seconds: 20))) {
        throw StateError('服务器代理已关闭');
      }
      final response = utf8.decode(await decode(frames.current));
      if (response != 'OK') throw StateError('$host:$targetPort $response');
      await relay(send, () async {
        while (await frames.moveNext()) {
          await writeLocal(await decode(frames.current));
        }
      });
    } catch (error) {
      // Browsers cancel speculative connections and old requests on navigation.
      // Those local cancellations are not failures of the configured server.
      if (!_closed && error is! _BrowserClientDisconnected) {
        final message = error is StateError ? error.message : error;
        onError?.call(
          '服务器 ${api._origin.host}:${api._origin.port}'
          '${target == null ? '' : ' → $target'}：$message',
        );
      }
      if (!granted && directHost == null) {
        try {
          client.add(
            http
                ? _httpError('502 Bad Gateway')
                : [5, 1, 0, 1, 0, 0, 0, 0, 0, 0],
          );
          await client.flush();
        } catch (_) {}
      }
    } finally {
      // Flush the final response before closing; destroy() can truncate TLS/HTTP.
      try {
        await client.close().timeout(const Duration(seconds: 2));
      } catch (_) {
        client.destroy();
      }
      _clients.remove(client);
      if (tunnel != null) {
        _tunnels.remove(tunnel);
        unawaited(tunnel.close());
      }
      unawaited(reader.close());
    }
  }

  static List<int> _httpError(
    String status, {
    String challenge = '',
  }) => ascii.encode(
    'HTTP/1.1 $status\r\n${challenge}Content-Length: 0\r\nConnection: close\r\n\r\n',
  );
}

/// WebView2 uses an HTTP proxy because Chromium does not negotiate SOCKS5
/// passwords. CONNECT becomes a tunnel only after the remote server accepts.
/// Plain HTTP is forwarded as exactly one origin-form request per socket.
class _BrowserHttpRequest {
  _BrowserHttpRequest(this.host, this.port, this.head, this.length);
  final String host;
  final int port;
  final List<int> head;
  final int? length; // null for a chunked upload
  bool get connect => head.isEmpty;

  static final _token = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");

  static Future<_BrowserHttpRequest?> read(
    _BrowserSocketReader reader,
    String password,
  ) async {
    const invalid = FormatException('无效的代理请求');
    const limit = 64 * 1024;
    final start = await reader.line(limit);
    final parts = start.split(' ');
    if (parts.length != 3 ||
        !_token.hasMatch(parts.first) ||
        (parts.last != 'HTTP/1.1' && parts.last != 'HTTP/1.0')) {
      throw invalid;
    }
    final headers = <String, List<String>>{};
    var remaining = limit - start.length - 2;
    while (true) {
      final line = await reader.line(remaining);
      if (line.isEmpty) break;
      remaining -= line.length + 2;
      final colon = line.indexOf(':');
      if (colon < 1 || !_token.hasMatch(line.substring(0, colon))) {
        throw invalid;
      }
      final key = line.substring(0, colon).toLowerCase();
      (headers[key] ??= []).add(line.substring(colon + 1).trim());
    }
    final auth = headers['proxy-authorization'];
    final expected = base64Encode(ascii.encode('browser:$password'));
    if (auth == null ||
        auth.length != 1 ||
        !auth.single.toLowerCase().startsWith('basic ') ||
        auth.single.substring(6) != expected) {
      return null;
    }

    final method = parts.first;
    final connect = method == 'CONNECT';
    final target = parts[1];
    final uri = Uri.tryParse(connect ? '//$target' : target);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535 ||
        !RegExp(r'^[0-9A-Za-z._:-]+$').hasMatch(uri.host)) {
      throw invalid;
    }
    final sizes = headers['content-length'];
    final encoding = headers['transfer-encoding'];
    if (connect) {
      if (!uri.hasPort ||
          uri.path.isNotEmpty ||
          uri.hasQuery ||
          encoding != null ||
          (sizes != null && (sizes.length != 1 || sizes.single != '0'))) {
        throw invalid;
      }
      return _BrowserHttpRequest(uri.host, uri.port, const [], 0);
    }
    if (uri.scheme != 'http') throw invalid;
    int? length = 0;
    if (encoding != null) {
      if (sizes != null ||
          encoding.length != 1 ||
          encoding.single.toLowerCase() != 'chunked') {
        throw invalid;
      }
      length = null;
    } else if (sizes != null) {
      if (sizes.length != 1 ||
          !RegExp(r'^[0-9]{1,18}$').hasMatch(sizes.single)) {
        throw invalid;
      }
      length = int.parse(sizes.single);
    }

    final skip = {
      'host',
      'connection',
      'keep-alive',
      'te',
      'trailer',
      'upgrade',
      'content-length',
      'transfer-encoding',
      for (final value in headers['connection'] ?? const <String>[])
        for (final item in value.split(',')) item.trim().toLowerCase(),
    };
    final path = uri.path.isEmpty ? '/' : uri.path;
    final query = uri.hasQuery ? '?${uri.query}' : '';
    final head = [
      '$method $path$query HTTP/1.1',
      'Host: ${uri.authority}',
      'Connection: close',
      if (length == null) 'Transfer-Encoding: chunked',
      if (sizes != null) 'Content-Length: $length',
      for (final header in headers.entries)
        if (!skip.contains(header.key) && !header.key.startsWith('proxy-'))
          for (final value in header.value) '${header.key}: $value',
      '',
      '',
    ].join('\r\n');
    return _BrowserHttpRequest(uri.host, uri.port, latin1.encode(head), length);
  }

  Future<void> sendRequest(
    _BrowserSocketReader reader,
    Future<void> Function(List<int>) send,
  ) async {
    Future<void> copy(int count) async {
      while (count > 0) {
        final bytes = await reader.take(min(count, 64 * 1024));
        await send(bytes);
        count -= bytes.length;
      }
    }

    await send(head);
    if (length != null) return copy(length!);
    while (true) {
      final line = await reader.line(4096);
      final size = line.split(';').first;
      if (!RegExp(r'^[0-9a-fA-F]{1,15}$').hasMatch(size)) {
        throw const FormatException('无效的分块大小');
      }
      final count = int.parse(size, radix: 16);
      if (count == 0) {
        // End the request here. Don't pass trailers or another proxy request.
        await send(ascii.encode('0\r\n\r\n'));
        return;
      }
      await send(ascii.encode('$size\r\n'));
      await copy(count);
      if ((await reader.line(2)).isNotEmpty) {
        throw const FormatException('无效的分块结尾');
      }
      await send(const [13, 10]);
    }
  }
}

class _BrowserClientDisconnected implements Exception {
  const _BrowserClientDisconnected();
}

class _BrowserSocketReader {
  _BrowserSocketReader(Socket socket)
    : iterator = StreamIterator<Uint8List>(socket);
  final StreamIterator<Uint8List> iterator;
  final pending = <int>[];
  int _offset = 0;

  Future<bool> advance() async {
    try {
      return await iterator.moveNext();
    } on SocketException {
      throw const _BrowserClientDisconnected();
    }
  }

  // Compact only when receiving a new packet, not for each header line.
  Future<void> _fill() async {
    if (_offset != 0) {
      pending.removeRange(0, _offset);
      _offset = 0;
    }
    if (!await advance().timeout(const Duration(seconds: 30))) {
      throw const _BrowserClientDisconnected();
    }
    pending.addAll(iterator.current);
  }

  Future<String> line(int limit) async {
    var scanned = 0;
    while (true) {
      final end = pending.indexOf(10, _offset + scanned);
      if (end >= 0) {
        if (end <= _offset ||
            end - _offset >= limit ||
            pending[end - 1] != 13) {
          throw const FormatException('代理请求行无效');
        }
        final line = String.fromCharCodes(pending, _offset, end - 1);
        _offset = end + 1;
        if (line.contains(RegExp(r'[\x00-\x08\x0a-\x1f\x7f]'))) {
          throw const FormatException('代理请求包含控制字符');
        }
        return line;
      }
      scanned = pending.length - _offset;
      if (scanned >= limit) throw const FormatException('代理请求头过长');
      await _fill();
    }
  }

  Future<List<int>> take(int count) async {
    while (pending.length - _offset < count) {
      await _fill();
    }
    final bytes = pending.sublist(_offset, _offset + count);
    _offset += count;
    return bytes;
  }

  Future<List<int>?> next() async {
    if (_offset < pending.length) {
      final bytes = pending.sublist(_offset);
      pending.clear();
      _offset = 0;
      return bytes;
    }
    return await advance() ? iterator.current : null;
  }

  Future<void> close() => iterator.cancel();
}

class BrowserPanel extends StatefulWidget {
  const BrowserPanel({super.key, required this.api}) : channel = null;

  @visibleForTesting
  const BrowserPanel.withChannel({
    super.key,
    required this.api,
    required MethodChannel this.channel,
  });

  final ServerApi api;
  final MethodChannel? channel;
  @override
  State<BrowserPanel> createState() => _BrowserPanelState();
}

class _BrowserPanelState extends State<BrowserPanel> {
  final downloads = _BrowserDownloads();
  final tabs = [_BrowserTab(0)];
  late _BrowserTab current = tabs.first;
  int nextId = 1;
  final addressFocus = FocusNode();
  final panelFocus = FocusNode();
  BrowserProxyServer? proxy;
  MethodChannel? channel;
  WindowsBrowser? windows;
  bool get enabled => channel != null || windows != null;
  bool get useWindows => defaultTargetPlatform == TargetPlatform.windows;
  bool ready = false;
  bool runtimeMissing = false;
  String? proxyError;
  Timer? proxyTimer;

  String get server {
    final origin = widget.api._origin;
    final host = origin.host.contains(':') ? '[${origin.host}]' : origin.host;
    final address = '$host:${origin.port}';
    return widget.api is SshBrowserTransport ? 'SSH · $address' : address;
  }

  @override
  void initState() {
    super.initState();
    if (widget.channel != null) {
      channel = widget.channel!..setMethodCallHandler(_receive);
    } else if (Platform.isMacOS || useWindows) {
      unawaited(_prepare());
    }
  }

  Future<void> _prepare() async {
    final instance = BrowserProxyServer(widget.api, onError: _proxyError);
    proxy = instance;
    try {
      await instance.start(http: useWindows);
      if (!mounted) return;
      if (useWindows) {
        final browser = await WindowsBrowser.open(
          port: instance.port,
          realm: instance.realm,
          password: instance.password,
          receive: _receive,
        );
        if (!mounted) {
          await browser.close();
          return;
        }
        windows = browser;
      }
      unawaited(BrowserProxyTickets.forApi(widget.api).warm());
      setState(() => ready = true);
    } catch (e) {
      await instance.close();
      if (!mounted) return;
      setState(() {
        proxy = null;
        runtimeMissing = e is WebViewRuntimeMissing;
        proxyError = runtimeMissing
            ? _ui(context, '请安装 Microsoft Edge WebView2 运行时后重试')
            : '${_ui(context, '浏览器初始化失败')} · $e';
      });
    }
  }

  @override
  void dispose() {
    downloads.dispose();
    channel?.setMethodCallHandler(null);
    unawaited(windows?.close());
    unawaited(proxy?.close());
    proxyTimer?.cancel();
    addressFocus.dispose();
    panelFocus.dispose();
    for (final tab in tabs) {
      tab.dispose();
    }
    super.dispose();
  }

  void _proxyError(String message) {
    if (!mounted) return;
    proxyTimer?.cancel();
    setState(() => proxyError = message);
    proxyTimer = Timer(
      const Duration(seconds: 7),
      () => setState(() => proxyError = null),
    );
  }

  void _showError(_BrowserTab tab, String message) {
    if (!mounted || !tabs.contains(tab)) return;
    tab.clearError();
    setState(() => tab.error = message);
    tab.errorTimer = Timer(
      const Duration(seconds: 7),
      () => setState(tab.clearError),
    );
  }

  void _windowTitle() {
    context
        .getInheritedWidgetOfExactType<_DesktopWindowTitleScope>()
        ?.onTitleChanged(current.title.isEmpty ? '浏览器' : current.title);
  }

  Future<void> _send(String method, _BrowserTab tab, {String? url}) async {
    try {
      if (windows != null) {
        await windows!.send(method, tab.id, url: url);
      } else {
        await channel?.invokeMethod<void>(method, {
          'tabId': tab.id,
          'url': ?url,
        });
      }
    } catch (error) {
      tab.loading = false;
      _showError(tab, '$error');
    }
  }

  void _activate(_BrowserTab tab) {
    current.clearHover();
    setState(() => current = tab);
    _windowTitle();
    if (tab.hasPage) {
      panelFocus.requestFocus();
      unawaited(_send('selectTab', tab));
    } else {
      unawaited(_send('hideTabs', tab));
      addressFocus.requestFocus();
    }
  }

  void _newTab() {
    final tab = _BrowserTab(nextId++);
    tabs.add(tab);
    _activate(tab);
  }

  void _close(_BrowserTab tab) {
    final index = tabs.indexOf(tab);
    if (index < 0) return;
    unawaited(_send('closeTab', tab));
    setState(() => tabs.removeAt(index));
    if (current == tab) {
      if (tabs.isEmpty) {
        _newTab();
      } else {
        _activate(tabs[min(index, tabs.length - 1)]);
      }
    }
    // The current frame's text fields still use this tab's controllers
    // while focus moves to the next tab.
    tab.clearError();
    WidgetsBinding.instance.addPostFrameCallback((_) => tab.dispose());
  }

  void _shortcut(String action) {
    switch (action) {
      case 'new':
        _newTab();
      case 'close':
        _close(current);
      case 'address':
        addressFocus.requestFocus();
        current.address.selection = TextSelection(
          baseOffset: 0,
          extentOffset: current.address.text.length,
        );
      case 'previous':
      case 'next':
        final delta = action == 'next' ? 1 : -1;
        _activate(tabs[(tabs.indexOf(current) + delta) % tabs.length]);
    }
  }

  Future<dynamic> _receive(MethodCall call) async {
    if (!mounted || call.arguments is! Map) return null;
    final event = call.arguments as Map;
    if (call.method == 'download') {
      downloads.update(event);
      return null;
    }
    final id = event['tabId'];
    if (id is! int) return null;
    final tab = tabs.where((item) => item.id == id).firstOrNull;
    if (call.method == 'newTab') {
      // The native browser owns the popup and its original request, including
      // any POST body or window.open relationship.
      if (id >= 0 || tab != null) return null;
      final child = _BrowserTab(id);
      final source = tabs.indexWhere(
        (item) => item.id == event['sourceId'] && item.hasPage,
      );
      if (source < 0) {
        unawaited(_send('closeTab', child));
        child.dispose();
        return null;
      }
      final url = event['url'] as String? ?? '';
      child.hasPage = true;
      child.title = browserPageTitle('', url);
      child.address.text = url;
      setState(() => tabs.insert(source + 1, child));
      if (tabs[source] == current) _activate(child);
      return null;
    }
    // Late events must never update the page which replaced a closed tab.
    if (tab == null) return null;
    switch (call.method) {
      case 'closeTab':
        _close(tab);
      case 'shortcut':
        if (tab == current) _shortcut(event['action'] as String? ?? '');
      case 'loopback':
        final uri = Uri.tryParse(event['url'] as String? ?? '');
        if (uri == null || !tab.hasPage || proxy == null) return false;
        await proxy!.ensureLoopback(uri.host, uri.port);
        return mounted && tabs.contains(tab) && tab.hasPage;
      case 'event':
        if (tab.hasPage) _update(tab, event);
    }
    return null;
  }

  void _update(_BrowserTab tab, Map event) {
    if (event['type'] == 'selection') {
      setState(() => tab.hasSelection = event['selected'] == true);
      return;
    }
    final url = event['url'] as String? ?? '';
    if (event['type'] == 'hover') {
      if (tab != current) return;
      final cursor = event['cursor'] as String? ?? 'basic';
      if (tab.hoverUrl != url || tab.hoverCursor != cursor) {
        setState(() {
          tab.hoverUrl = url;
          tab.hoverCursor = cursor;
        });
      }
      return;
    }
    setState(() {
      tab.title = browserPageTitle(
        event['title'] as String? ?? '',
        url.isEmpty ? tab.address.text : url,
      );
      tab.loading = event['loading'] == true;
      tab.back = event['back'] == true;
      tab.forward = event['forward'] == true;
      if (url.isNotEmpty && !tab.editing && tab.address.text != url) {
        tab.address.text = url;
      }
      if (event['error'] is String) {
        _showError(tab, '服务器 $server：${event['error']}');
      } else if (!tab.loading && url.isNotEmpty) {
        tab.clearError();
      }
    });
    if (tab == current) _windowTitle();
  }

  void _home() {
    final tab = current;
    unawaited(_send('home', tab));
    setState(() {
      tab.address.clear();
      tab.search.clear();
      tab.clearHover();
      tab.clearError();
      tab.hasPage = tab.loading = tab.hasSelection = tab.editing = false;
      tab.back = tab.forward = false;
      tab.title = '';
    });
    _windowTitle();
  }

  void _navigate([String? value]) {
    if (!enabled) return;
    final tab = current;
    final url = browserUrlFrom(value ?? tab.address.text);
    final uri = Uri.tryParse(url);
    if (url.isEmpty) return;
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty) {
      _showError(tab, '请输入 HTTP 或 HTTPS 网址');
      return;
    }
    panelFocus.requestFocus();
    final needsView = !tab.hasPage;
    setState(() {
      tab.address.text = url;
      tab.title = uri.host;
      tab.editing = tab.hasSelection = false;
      tab.loading = tab.hasPage = true;
      tab.clearError();
      tab.clearHover();
    });
    _windowTitle();
    if (needsView) unawaited(_send('selectTab', tab));
    unawaited(_send('load', tab, url: url));
  }

  Widget _toolbar() {
    final tab = current;
    final dark = Theme.of(context).brightness == Brightness.dark;
    Widget button(String label, IconData icon, VoidCallback? press) =>
        IconButton(
          tooltip: _ui(context, label),
          onPressed: press,
          constraints: const BoxConstraints.tightFor(width: 32, height: 32),
          padding: EdgeInsets.zero,
          icon: Icon(icon, size: 19),
        );
    void history(String method) {
      tab.editing = false;
      unawaited(_send(method, tab));
    }

    return ColoredBox(
      color: dark ? const Color(0xff303034) : const Color(0xfff5f5f7),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 7, 10, 7),
        child: Row(
          children: [
            button(
              '后退',
              Icons.arrow_back_ios_new_rounded,
              tab.back ? () => history('back') : null,
            ),
            button(
              '前进',
              Icons.arrow_forward_ios_rounded,
              tab.forward ? () => history('forward') : null,
            ),
            button('开始页', Icons.home_outlined, _home),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                key: const ValueKey('browser-address'),
                controller: tab.address,
                focusNode: addressFocus,
                style: const TextStyle(fontSize: 13),
                textInputAction: TextInputAction.go,
                onChanged: (_) => tab.editing = true,
                onSubmitted: _navigate,
                decoration: InputDecoration(
                  hintText: _ui(context, '输入网址或搜索内容'),
                  isDense: true,
                  filled: true,
                  fillColor: dark ? Colors.white10 : Colors.white,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  suffixIconConstraints: const BoxConstraints.tightFor(
                    width: 32,
                    height: 32,
                  ),
                  suffixIcon: button(
                    tab.loading ? '停止' : '刷新',
                    tab.loading ? Icons.close : Icons.refresh_rounded,
                    tab.hasPage
                        ? () => history(tab.loading ? 'stop' : 'reload')
                        : null,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(9),
                    borderSide: BorderSide(
                      color: dark ? Colors.white12 : Colors.black12,
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(9),
                    borderSide: const BorderSide(
                      color: Color(0xff378cfa),
                      width: 2,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 5),
            button(
              '复制选中内容',
              Icons.copy_outlined,
              tab.hasSelection ? () => _send('copy', tab) : null,
            ),
            const SizedBox(width: 5),
            FilledButton(
              onPressed: enabled ? _navigate : null,
              style: FilledButton.styleFrom(
                foregroundColor: Colors.white,
                backgroundColor: const Color(0xff087af0),
                minimumSize: const Size(48, 30),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.standard,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
              child: const _UiLabel('访问', style: TextStyle(fontSize: 13)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _viewport() {
    final tab = current;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (windows != null)
          windows!.viewport(context, tab.id)
        // The same AppKit view hosts all tabs for the lifetime of this window.
        else if (ready)
          Offstage(
            offstage: !tab.hasPage,
            child: MouseRegion(
              cursor: switch (tab.hoverCursor) {
                'click' => SystemMouseCursors.click,
                'text' => SystemMouseCursors.text,
                _ => SystemMouseCursors.basic,
              },
              onExit: (_) {
                if (mounted && tab == current) setState(tab.clearHover);
              },
              child: AppKitView(
                viewType: 'xingxun/local-browser',
                gestureRecognizers: {
                  Factory<EagerGestureRecognizer>(
                    () => EagerGestureRecognizer(),
                  ),
                },
                creationParams: {
                  'port': proxy!.port,
                  'password': proxy!.password,
                },
                creationParamsCodec: const StandardMessageCodec(),
                onPlatformViewCreated: (id) {
                  if (!mounted) return;
                  final connection = MethodChannel('xingxun/browser/$id');
                  connection.setMethodCallHandler(_receive);
                  setState(() => channel = connection);
                },
              ),
            ),
          ),
        if (!tab.hasPage)
          BrowserStartPage(
            key: ValueKey(tab.id),
            server: server,
            viaSsh: widget.api is SshBrowserTransport,
            queryController: tab.search,
            enabled: enabled,
            onNavigate: _navigate,
          ),
        if (tab.loading)
          const Align(
            alignment: Alignment.topCenter,
            child: LinearProgressIndicator(minHeight: 2),
          ),
      ],
    );
  }

  Widget _statusBar() {
    final tab = current;
    // WebKit's generic connection error can otherwise hide a forwarding denial.
    final error = widget.api is SshBrowserTransport
        ? proxyError ?? tab.error
        : tab.error ?? proxyError;
    final theme = Theme.of(context);
    final color = error == null
        ? theme.colorScheme.onSurfaceVariant
        : theme.colorScheme.error;
    final modifier = useWindows ? 'Ctrl+' : '⌘';
    final control = useWindows ? 'Ctrl+' : '⌃';
    final status = enabled
        ? tab.hasPage
              ? '${_ui(context, '服务器出口')}  $server'
              : '${modifier}T  ${_ui(context, '新建标签页')}      ${modifier}W  ${_ui(context, '关闭标签页')}      ${control}Tab  ${_ui(context, '切换标签页')}'
        : !Platform.isMacOS && !useWindows
        ? _ui(context, '内置浏览器支持 macOS 和 Windows')
        : _ui(context, '正在准备服务器代理…');
    return Container(
      key: const ValueKey('browser-status-bar'),
      constraints: const BoxConstraints(minHeight: 28),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      child: Row(
        children: [
          Icon(
            error != null
                ? Icons.info_outline
                : tab.hasPage
                ? Icons.public
                : Icons.keyboard_outlined,
            size: 14,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              error ?? (tab.hoverUrl.isEmpty ? status : tab.hoverUrl),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: color),
            ),
          ),
          if (runtimeMissing)
            TextButton(
              onPressed: () => Clipboard.setData(
                const ClipboardData(
                  text: 'https://developer.microsoft.com/microsoft-edge/webview2/#download-section',
                ),
              ),
              child: const _UiLabel('复制下载链接'),
            ),
          if (!enabled && proxy == null && proxyError != null)
            TextButton(
              onPressed: () {
                setState(() {
                  runtimeMissing = false;
                  proxyError = null;
                });
                unawaited(_prepare());
              },
              child: const _UiLabel('重试'),
            )
          else if (error != null)
            IconButton(
              tooltip: _ui(context, '关闭提示'),
              onPressed: () => setState(() {
                tab.clearError();
                proxyError = null;
              }),
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.close, size: 14),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      for (final entry in {
        LogicalKeyboardKey.keyT: 'new',
        LogicalKeyboardKey.keyW: 'close',
        LogicalKeyboardKey.keyL: 'address',
      }.entries) ...{
        SingleActivator(entry.key, meta: true): () => _shortcut(entry.value),
        SingleActivator(entry.key, control: true): () => _shortcut(entry.value),
      },
      const SingleActivator(LogicalKeyboardKey.tab, control: true): () =>
          _shortcut('next'),
      const SingleActivator(
        LogicalKeyboardKey.tab,
        control: true,
        shift: true,
      ): () =>
          _shortcut('previous'),
    },
    child: Focus(
      focusNode: panelFocus,
      autofocus: true,
      child: Column(
        children: [
          _toolbar(),
          _BrowserTabStrip(
            tabs: tabs,
            current: current,
            onSelect: (tab) {
              if (tab != current && tabs.contains(tab)) _activate(tab);
            },
            onClose: _close,
            onNew: _newTab,
          ),
          Expanded(child: _viewport()),
          ListenableBuilder(
            listenable: downloads,
            builder: (context, _) => downloads.buildShelf(context),
          ),
          _statusBar(),
        ],
      ),
    ),
  );
}

typedef _WebDownload = ({String name, int received, int total, String state});

/// Download identity belongs to the browser window, independent of its tabs.
class _BrowserDownloads extends ChangeNotifier {
  final _items = <String, _WebDownload>{};
  final _expiry = <String, Timer>{};

  void update(Map event) {
    final id = event['id'];
    final name = event['name'];
    final state = event['state'];
    final received = event['received'];
    final total = event['total'];
    if (id is! String ||
        name is! String ||
        state is! String ||
        received is! int ||
        total is! int) {
      return;
    }
    _expiry.remove(id)?.cancel();
    _items[id] = (
      name: name,
      received: max(0, received),
      total: total,
      state: state,
    );
    if (state != 'running') {
      _expiry[id] = Timer(const Duration(seconds: 6), () {
        _items.remove(id);
        _expiry.remove(id);
        notifyListeners();
      });
    }
    notifyListeners();
  }

  @override
  void dispose() {
    for (final timer in _expiry.values) {
      timer.cancel();
    }
    super.dispose();
  }

  Widget buildShelf(BuildContext context) {
    if (_items.isEmpty) return const SizedBox.shrink();
    final en = _english(context);
    final theme = Theme.of(context);
    final items = _items.entries.toList().reversed.toList();
    return Container(
      key: const Key('browser-downloads'),
      height: 52.0 * min(2, items.length),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      child: ListView.builder(
        primary: false,
        itemExtent: 51,
        itemCount: items.length,
        itemBuilder: (context, index) {
          final entry = items[index];
          final item = entry.value;
          final done = item.state == 'done';
          final running = item.state == 'running';
          final fraction = item.total > 0
              ? (item.received / item.total).clamp(0.0, 1.0)
              : null;
          final amount = _formatSize(item.received);
          final detail = switch (item.state) {
            'done' => en ? 'Saved · $amount' : '已保存 · $amount',
            'failed' => en ? 'Download failed' : '下载失败',
            'cancelled' => en ? 'Cancelled' : '已取消',
            _ =>
              fraction == null
                  ? (en ? 'Downloaded $amount' : '已下载 $amount')
                  : '$amount / ${_formatSize(item.total)}   ${min(99, (fraction * 100).floor())}%',
          };
          final color = running
              ? theme.colorScheme.primary
              : done
              ? Colors.teal
              : theme.colorScheme.error;
          return Padding(
            key: ValueKey('web-download-${entry.key}'),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Icon(
                  running
                      ? Icons.download_rounded
                      : done
                      ? Icons.check_circle_outline
                      : Icons.info_outline,
                  color: color,
                  size: 19,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  detail,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: running
                            ? fraction
                            : done
                            ? 1
                            : 0,
                        minHeight: 3,
                        color: color,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

String browserUrlFrom(String value) {
  final input = value.trim();
  if (input.isEmpty || input.contains('://')) return input;
  final singleToken = !input.contains(RegExp(r'\s'));
  // A short intranet hostname with a port or a bracketed IPv6 literal is a
  // destination, not a search query.
  if (singleToken &&
      RegExp(r'^(?:[a-zA-Z0-9_-]+:\d+|\[[a-fA-F0-9:]+\](?::\d+)?)(?:[/?#]|$)')
          .hasMatch(input)) {
    return 'http://$input';
  }
  final host = input.split('/').first.split(':').first;
  if (singleToken && (host.contains('.') || host == 'localhost')) {
    final local =
        host == 'localhost' ||
        host.endsWith('.local') ||
        RegExp(r'^\d+\.\d+\.\d+\.\d+$').hasMatch(host);
    return '${local ? 'http' : 'https'}://$input';
  }
  return 'https://www.bing.com/search?q=${Uri.encodeComponent(input)}';
}

String browserTitleFrom(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty) return value;
  return '${uri.authority}${uri.path == '/' ? '' : uri.path}';
}

String browserPageTitle(String title, String url) {
  final value = title.trim();
  if (value.isNotEmpty) return value;
  final uri = Uri.tryParse(url);
  return uri != null && uri.host.isNotEmpty ? uri.host : '浏览器';
}

/// Start-page shortcuts only navigate after an explicit click; no remote assets.
class BrowserStartPage extends StatefulWidget {
  const BrowserStartPage({
    super.key,
    required this.server,
    required this.onNavigate,
    this.viaSsh = false,
    this.enabled = true,
    this.queryController,
  });
  final String server;
  final bool viaSsh;
  final TextEditingController? queryController;
  final ValueChanged<String> onNavigate;
  final bool enabled;
  @override
  State<BrowserStartPage> createState() => _BrowserStartPageState();
}

class _BrowserLandscape extends CustomPainter {
  const _BrowserLandscape(this.dark);
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final sky = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: dark
          ? const [Color(0xff102037), Color(0xff1c3349), Color(0xff36526a)]
          : const [Color(0xffd2e9ff), Color(0xfff1f8ff), Color(0xfffff4df)],
      stops: const [0, .58, .9],
    );
    final bounds = Offset.zero & size;
    canvas.drawRect(bounds, Paint()..shader = sky.createShader(bounds));

    final sun = Offset(size.width * .83, size.height * .21);
    final radius = size.shortestSide * .055;
    final glow = dark ? const Color(0xffb5dcff) : const Color(0xfffff4cd);
    canvas.drawCircle(
      sun,
      radius * 4,
      Paint()
        ..shader = ui.Gradient.radial(sun, radius * 4, [
          glow.withValues(alpha: dark ? .16 : .75),
          glow.withValues(alpha: 0),
        ]),
    );
    canvas.drawCircle(
      sun,
      radius,
      Paint()..color = dark ? const Color(0xffd7eaff) : const Color(0xfffffdf2),
    );

    // Keep the valley low behind the search controls at every window size.
    canvas.save();
    canvas.scale(size.width, size.height);
    void ridge(Path path, Color color) {
      path
        ..lineTo(1, 1)
        ..lineTo(0, 1)
        ..close();
      canvas.drawPath(path, Paint()..color = color);
    }

    ridge(
      Path()
        ..moveTo(0, .69)
        ..cubicTo(.07, .71, .10, .64, .16, .69)
        ..cubicTo(.30, .79, .42, .89, .62, .81)
        ..cubicTo(.74, .78, .80, .64, .87, .67)
        ..cubicTo(.93, .70, .96, .59, 1, .61),
      dark ? const Color(0xff253e56) : const Color(0xffd4e5f1),
    );
    ridge(
      Path()
        ..moveTo(0, .73)
        ..cubicTo(.12, .76, .20, .87, .36, .85)
        ..cubicTo(.56, .83, .60, .96, .80, .80)
        ..cubicTo(.89, .74, .92, .78, 1, .70),
      dark ? const Color(0xff1b3148) : const Color(0xffbcd6e9),
    );
    ridge(
      Path()
        ..moveTo(0, .80)
        ..cubicTo(.18, .96, .26, .88, .42, .94)
        ..cubicTo(.65, 1.02, .78, .86, 1, .82),
      dark ? const Color(0xff102539) : const Color(0xff9fc5d9),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BrowserLandscape oldDelegate) => dark != oldDelegate.dark;
}

class _BrowserStartPageState extends State<BrowserStartPage> {
  TextEditingController? _localQuery;
  TextEditingController get query =>
      widget.queryController ?? (_localQuery ??= TextEditingController());
  @override
  void dispose() {
    _localQuery?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return CustomPaint(
      painter: _BrowserLandscape(colors.brightness == Brightness.dark),
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset(
                  'assets/macos-icons/browser.png',
                  width: 64,
                  height: 64,
                ),
                const SizedBox(height: 12),
                Text(
                  _ui(context, '开始浏览'),
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  _ui(
                    context,
                    widget.viaSsh
                        ? '通过 SSH 浏览，127.0.0.1 指向远端服务器'
                        : '在本机浏览，通过服务器探索网络',
                  ),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 24),
                TextField(
                  controller: query,
                  textInputAction: TextInputAction.go,
                  onSubmitted: widget.enabled ? widget.onNavigate : null,
                  decoration: InputDecoration(
                    hintText: _ui(context, '搜索或输入网址'),
                    filled: true,
                    fillColor: colors.surface,
                    prefixIcon: const Icon(Icons.search, size: 21),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 18,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(18),
                      borderSide: BorderSide(color: colors.outlineVariant),
                    ),
                    suffixIcon: IconButton(
                      tooltip: _ui(context, '前往'),
                      onPressed: widget.enabled
                          ? () => widget.onNavigate(query.text)
                          : null,
                      icon: const Icon(Icons.arrow_forward, size: 20),
                    ),
                  ),
                ),
                const SizedBox(height: 22),
                Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: [
                    for (final site in const [
                      ('Bing', 'https://www.bing.com', Icons.search),
                      ('GitHub', 'https://github.com', Icons.code),
                      ('百度', 'https://www.baidu.com', Icons.language),
                    ])
                      OutlinedButton.icon(
                        onPressed: widget.enabled
                            ? () => widget.onNavigate(site.$2)
                            : null,
                        icon: Icon(site.$3, size: 17),
                        label: Text(site.$1),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 14,
                          ),
                          side: BorderSide(color: colors.outlineVariant),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 24),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.hub_outlined,
                      size: 14,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        '${_ui(context, '服务器出口')}  ${widget.server}',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// WebKit bypasses proxies for loopback. Bind only those loopback ports and
/// forward their raw TCP streams through the same authenticated server tunnel.
class _BrowserLoopbackBinding {
  _BrowserLoopbackBinding(this.key, this.port);
  final Object key;
  final int port;
  final owners = <BrowserProxyServer>{};
  final listeners = <ServerSocket>[];
  static final bindings = <int, Future<_BrowserLoopbackBinding>>{};
  // Even identical SSH endpoints may belong to different authenticated sessions.
  static Object serverKey(BrowserProxyServer proxy) =>
      proxy.api is SshBrowserTransport
      ? proxy.api
      : '${proxy.api.profile.origin}:${base64Encode(proxy.api._secret)}';
  static Future<void> acquire(BrowserProxyServer proxy, int port) async {
    var pending = bindings[port];
    if (pending == null) {
      pending = _open(serverKey(proxy), port);
      bindings[port] = pending;
    }
    final _BrowserLoopbackBinding binding;
    try {
      binding = await pending;
    } catch (_) {
      if (identical(bindings[port], pending)) bindings.remove(port);
      rethrow;
    }
    if (binding.key != serverKey(proxy)) {
      throw StateError('本机端口 $port 已用于其他服务器的 localhost 映射');
    }
    if (proxy._closed) {
      if (binding.owners.isEmpty) {
        bindings.remove(port);
        for (final listener in binding.listeners) {
          await listener.close();
        }
      }
      throw StateError('浏览器代理已关闭');
    }
    binding.owners.add(proxy);
  }

  static Future<_BrowserLoopbackBinding> _open(Object key, int port) async {
    final binding = _BrowserLoopbackBinding(key, port);
    try {
      for (final address in [
        InternetAddress.loopbackIPv4,
        InternetAddress.loopbackIPv6,
      ]) {
        final listener = await ServerSocket.bind(
          address,
          port,
          v6Only: address.type == InternetAddressType.IPv6,
        );
        binding.listeners.add(listener);
        listener.listen((client) {
          final owner = binding.owners
              .where((owner) => !owner._closed)
              .firstOrNull;
          if (owner == null) {
            client.destroy();
            return;
          }
          owner._clients.add(client);
          unawaited(
            owner._handle(
              client,
              directHost: address.type == InternetAddressType.IPv6
                  ? 'localhost'
                  : '127.0.0.1',
              directPort: port,
            ),
          );
        });
      }
      return binding;
    } catch (_) {
      for (final listener in binding.listeners) {
        await listener.close();
      }
      throw StateError('本机端口 $port 已被占用，无法映射服务器的 localhost；请关闭占用该端口的本机服务后重试');
    }
  }

  static Future<void> release(BrowserProxyServer proxy) async {
    for (final entry in bindings.entries.toList()) {
      final _BrowserLoopbackBinding binding;
      try {
        binding = await entry.value;
      } catch (_) {
        continue;
      }
      if (!binding.owners.remove(proxy)) continue;
      if (binding.owners.isEmpty &&
          identical(bindings[entry.key], entry.value)) {
        bindings.remove(entry.key);
        for (final listener in binding.listeners) {
          await listener.close();
        }
      }
    }
  }
}
