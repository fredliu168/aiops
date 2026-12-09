part of 'main.dart';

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

/// Loopback-only authenticated SOCKS5. DNS and TCP connections are made remotely.
class BrowserProxyServer {
  BrowserProxyServer(this.api, {this.onError});
  final ServerApi api;
  final void Function(String)? onError;
  final String password = base64UrlEncode(
    List.generate(24, (_) => Random.secure().nextInt(256)),
  );
  ServerSocket? _listener;
  final _clients = <Socket>{};
  final _tunnels = <WebSocket>{};
  bool _closed = false;
  int get port => _listener!.port;
  Future<void> start() async {
    _listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await _listener!.close();
      return;
    }
    _listener!.listen((socket) {
      _clients.add(socket);
      unawaited(_handle(socket));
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
    _closed = true;
    await _BrowserLoopbackBinding.release(this);
    await _listener?.close();
    for (final client in _clients.toList()) {
      client.destroy();
    }
    for (final tunnel in _tunnels.toList()) {
      unawaited(tunnel.close());
    }
  }

  Future<void> _handle(
    Socket client, {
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
      if (directHost != null && directPort != null) {
        host = directHost;
        targetPort = directPort;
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
        final request = await reader.take(4);
        if (request[0] != 5 || request[1] != 1 || request[2] != 0) {
          throw StateError('仅支持 TCP 代理');
        }
        switch (request[3]) {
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
      target = '$host:$targetPort';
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
      final origin = api._origin;
      final ws = await WebSocket.connect(
        origin
            .replace(
              scheme: origin.scheme == 'https' ? 'wss' : 'ws',
              path: '/v1/browser-proxy',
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
      }

      if (ticket.protocol == 'tcp.aesgcm.v2') {
        await send(utf8.encode(jsonEncode({'host': host, 'port': targetPort})));
      }

      if (!await frames.moveNext().timeout(const Duration(seconds: 20))) {
        throw StateError('服务器代理已关闭');
      }
      final response = utf8.decode(await decode(frames.current));
      if (response != 'OK') throw StateError('$host:$targetPort $response');
      if (directHost == null) {
        await writeLocal([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
      }
      granted = true;
      Future<void> upload() async {
        while (true) {
          final bytes = await reader.next();
          if (bytes == null) break;
          await send(bytes);
        }
      }

      Future<void> download() async {
        while (await frames.moveNext()) {
          await writeLocal(await decode(frames.current));
        }
      }

      await Future.any([upload(), download()]);
    } catch (error) {
      // WebKit cancels speculative connections and old requests on navigation.
      // Those local cancellations are not failures of the configured server.
      if (!_closed && error is! _BrowserClientDisconnected) {
        onError?.call(
          '服务器 ${api._origin.host}:${api._origin.port}'
          '${target == null ? '' : ' → $target'}：$error',
        );
      }
      if (!granted && directHost == null) {
        try {
          client.add([5, 1, 0, 1, 0, 0, 0, 0, 0, 0]);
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
}

class _BrowserClientDisconnected implements Exception {
  const _BrowserClientDisconnected();
}

class _BrowserSocketReader {
  _BrowserSocketReader(Socket socket)
    : iterator = StreamIterator<Uint8List>(socket);
  final StreamIterator<Uint8List> iterator;
  List<int> pending = [];
  Future<bool> advance() async {
    try {
      return await iterator.moveNext();
    } on SocketException {
      throw const _BrowserClientDisconnected();
    }
  }

  Future<List<int>> take(int count) async {
    while (pending.length < count) {
      if (!await advance().timeout(const Duration(seconds: 30))) {
        throw const _BrowserClientDisconnected();
      }
      pending.addAll(iterator.current);
    }
    final bytes = pending.sublist(0, count);
    pending = pending.sublist(count);
    return bytes;
  }

  Future<List<int>?> next() async {
    if (pending.isNotEmpty) {
      final bytes = pending;
      pending = [];
      return bytes;
    }
    return await advance() ? iterator.current : null;
  }

  Future<void> close() => iterator.cancel();
}

class BrowserPanel extends StatefulWidget {
  const BrowserPanel({super.key, required this.api});
  final ServerApi api;
  @override
  State<BrowserPanel> createState() => _BrowserPanelState();
}

class _BrowserPanelState extends State<BrowserPanel> {
  final address = TextEditingController();
  late final BrowserProxyServer proxy;
  MethodChannel? channel;
  bool ready = false, loading = false, back = false, forward = false;
  bool hasNavigated = false, hasSelection = false;
  String status = '正在准备服务器代理…';
  String? error;
  String pageTitle = '浏览器';
  String hoverUrl = '', hoverCursor = 'basic';
  Timer? _errorTimer;
  void _showError(String message) {
    if (!mounted) return;
    _errorTimer?.cancel();
    setState(() => error = message);
    _errorTimer = Timer(const Duration(seconds: 7), _clearError);
  }

  void _clearError() {
    _errorTimer?.cancel();
    if (mounted) setState(() => error = null);
  }

  @override
  void initState() {
    super.initState();
    proxy = BrowserProxyServer(widget.api, onError: _showError);
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    try {
      await proxy.start();
      unawaited(BrowserProxyTickets.forApi(widget.api).warm());
      if (mounted) {
        setState(() {
          ready = true;
          status =
              '本地浏览器 · 服务器出口 ${widget.api._origin.host}:${widget.api._origin.port}';
        });
      }
    } catch (e) {
      if (mounted) {
        _showError('代理启动失败：$e');
      }
    }
  }

  @override
  void dispose() {
    _errorTimer?.cancel();
    channel?.setMethodCallHandler(null);
    unawaited(proxy.close());
    address.dispose();
    super.dispose();
  }

  Future<void> attach(int id) async {
    setState(() => channel = MethodChannel('xingxun/browser/$id'));
    channel!.setMethodCallHandler((call) async {
      if (!mounted) return null;
      final event = Map<String, dynamic>.from(call.arguments as Map);
      if (call.method == 'loopback') {
        final uri = Uri.parse(event['url'] as String);
        await proxy.ensureLoopback(uri.host, uri.port);
        return true;
      }
      if (event['type'] == 'selection') {
        setState(() => hasSelection = event['selected'] == true);
        return null;
      }
      if (event['type'] == 'hover') {
        final url = event['url'] as String? ?? '';
        final cursor = event['cursor'] as String? ?? 'basic';
        if (hoverUrl != url || hoverCursor != cursor) {
          setState(() {
            hoverUrl = url;
            hoverCursor = cursor;
          });
        }
        return null;
      }
      final title = browserPageTitle(
        event['title'] as String? ?? '',
        event['url'] as String? ?? '',
      );
      context
          .getInheritedWidgetOfExactType<_DesktopWindowTitleScope>()
          ?.onTitleChanged(title);
      setState(() {
        pageTitle = title;
        loading = event['loading'] == true;
        back = event['back'] == true;
        forward = event['forward'] == true;
        if (event['url'] is String && !FocusScope.of(context).hasFocus) {
          address.text = event['url'];
        }
      });
      if (event['error'] is String) {
        _showError(
          '服务器 ${widget.api._origin.host}:${widget.api._origin.port}：${event['error']}',
        );
      } else if (!loading &&
          event['url'] is String &&
          (event['url'] as String).isNotEmpty) {
        _clearError();
      }
    });
  }

  Future<void> action(String method, [Object? args]) async {
    try {
      await channel?.invokeMethod<void>(method, args);
    } catch (e) {
      if (mounted) {
        setState(() => loading = false);
        _showError('$e');
      }
    }
  }

  Future<void> navigate([String? value]) async {
    final url = browserUrlFrom(value ?? address.text);
    final uri = Uri.tryParse(url);
    if (url.isEmpty) return;
    if (uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty) {
      _showError('请输入 HTTP 或 HTTPS 网址');
      return;
    }
    address.text = url;
    _clearError();
    setState(() {
      error = null;
      loading = true;
      hasNavigated = true;
    });
    await action('load', url);
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (context.getInheritedWidgetOfExactType<_DesktopWindowTitleScope>() ==
          null)
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
          child: Text(
            pageTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ),
      Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            IconButton(
              tooltip: '后退',
              onPressed: back ? () => action('back') : null,
              icon: const Icon(Icons.arrow_back, size: 18),
            ),
            IconButton(
              tooltip: '前进',
              onPressed: forward ? () => action('forward') : null,
              icon: const Icon(Icons.arrow_forward, size: 18),
            ),
            IconButton(
              tooltip: loading ? '停止' : '刷新',
              onPressed: channel == null
                  ? null
                  : () => action(loading ? 'stop' : 'reload'),
              icon: Icon(loading ? Icons.close : Icons.refresh, size: 18),
            ),
            IconButton(
              tooltip: '复制选中内容',
              onPressed: hasSelection ? () => action('copy') : null,
              icon: const Icon(Icons.copy_outlined, size: 18),
            ),
            IconButton(
              tooltip: '开始页',
              onPressed: () {
                action('home');
                address.clear();
                _clearError();
                setState(() {
                  hasNavigated = false;
                  loading = false;
                  pageTitle = '浏览器';
                });
                context
                    .getInheritedWidgetOfExactType<_DesktopWindowTitleScope>()
                    ?.onTitleChanged('浏览器');
              },
              icon: const Icon(Icons.home_outlined, size: 18),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                key: const ValueKey('browser-address'),
                controller: address,
                textInputAction: TextInputAction.go,
                onSubmitted: (_) => navigate(),
                decoration: const InputDecoration(
                  hintText: '输入网址或搜索内容',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: channel == null ? null : () => navigate(),
              child: const Text('访问'),
            ),
          ],
        ),
      ),
      if (loading) const LinearProgressIndicator(minHeight: 2),
      Expanded(
        child: Stack(
          fit: StackFit.expand,
          children: [
            Offstage(
              offstage: !hasNavigated,
              child: !ready
                  ? const Center(child: CircularProgressIndicator())
                  : Platform.isMacOS
                  ? MouseRegion(
                      cursor: hoverCursor == 'click'
                          ? SystemMouseCursors.click
                          : hoverCursor == 'text'
                          ? SystemMouseCursors.text
                          : SystemMouseCursors.basic,
                      onExit: (_) {
                        if (mounted) {
                          setState(() {
                            hoverUrl = '';
                            hoverCursor = 'basic';
                          });
                        }
                      },
                      child: AppKitView(
                        viewType: 'xingxun/local-browser',
                        gestureRecognizers: {
                          Factory<EagerGestureRecognizer>(
                            () => EagerGestureRecognizer(),
                          ),
                        },
                        creationParams: {
                          'port': proxy.port,
                          'password': proxy.password,
                        },
                        creationParamsCodec: const StandardMessageCodec(),
                        onPlatformViewCreated: attach,
                      ),
                    )
                  : const Center(child: Text('内置浏览器当前支持 macOS')),
            ),
            if (!hasNavigated)
              BrowserStartPage(
                server: '${widget.api._origin.host}:${widget.api._origin.port}',
                enabled: channel != null,
                onNavigate: navigate,
              ),
          ],
        ),
      ),
      Container(
        key: const ValueKey('browser-status-bar'),
        constraints: const BoxConstraints(minHeight: 30),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: Theme.of(context).dividerColor),
          ),
        ),
        child: Row(
          children: [
            Icon(
              error == null ? Icons.public : Icons.info_outline,
              size: 14,
              color: error == null
                  ? muted
                  : Theme.of(context).colorScheme.error,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                error ?? (hoverUrl.isNotEmpty ? hoverUrl : status),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: error == null
                      ? muted
                      : Theme.of(context).colorScheme.error,
                ),
              ),
            ),
            if (error != null)
              IconButton(
                tooltip: '关闭提示',
                onPressed: _clearError,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 14),
              ),
          ],
        ),
      ),
    ],
  );
}

String browserUrlFrom(String value) {
  final input = value.trim();
  if (input.isEmpty || input.contains('://')) return input;
  final host = input.split('/').first.split(':').first;
  if (!input.contains(RegExp(r'\s')) &&
      (host.contains('.') || host == 'localhost')) {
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
    this.enabled = true,
  });
  final String server;
  final ValueChanged<String> onNavigate;
  final bool enabled;
  @override
  State<BrowserStartPage> createState() => _BrowserStartPageState();
}

class _BrowserStartPageState extends State<BrowserStartPage> {
  final query = TextEditingController();
  @override
  void dispose() {
    query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [colors.surface, colors.primary.withValues(alpha: .06)],
        ),
      ),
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
                  '开始浏览',
                  style: TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurface,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '在本机浏览，通过服务器探索网络',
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
                    hintText: '搜索或输入网址',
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
                      tooltip: '前往',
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
                        '服务器出口  ${widget.server}',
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
  final String key;
  final int port;
  final owners = <BrowserProxyServer>{};
  final listeners = <ServerSocket>[];
  static final bindings = <int, Future<_BrowserLoopbackBinding>>{};
  static String serverKey(BrowserProxyServer proxy) =>
      '${proxy.api.profile.origin}:${base64Encode(proxy.api._secret)}';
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

  static Future<_BrowserLoopbackBinding> _open(String key, int port) async {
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
