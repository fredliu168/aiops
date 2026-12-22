part of 'main.dart';

/// SSH hosts do not run the Playground API. Keep each saved connection's state
/// on this device and use its authenticated forwarding channel for model I/O.
class SshPlayground {
  factory SshPlayground.forProfile(ServerApi api, SshProfile profile) =>
      SshPlayground(api, profile._playgroundId);

  SshPlayground(this.api, String connectionId)
    : _scope = _scopeFor(connectionId) {
    if (api is! SshBrowserTransport) throw ArgumentError('SSH required');
  }
  final ServerApi api;
  final String _scope;

  static String _scopeFor(String connectionId) =>
      'ssh.playground.v1.$connectionId';

  static Iterable<String> _storedKeys(
    SharedPreferences prefs,
    SshProfile profile,
  ) {
    final prefix = '${_scopeFor(profile._playgroundId)}.';
    return prefs.getKeys().where((key) => key.startsWith(prefix));
  }

  static Future<void> _forget(
    SharedPreferences prefs,
    SshProfile profile,
  ) async {
    final scope = _scopeFor(profile._playgroundId);
    final raw = prefs.getString('$scope.config');
    if (raw != null) {
      final saved = jsonDecode(raw) as _Json;
      if (saved['credential'] != null) {
        await _secureStorage.delete(key: _keyName(scope, saved));
      }
    }
    for (final key in _storedKeys(prefs, profile)) {
      if (!await prefs.remove(key)) throw StateError('无法删除本机 Playground 数据');
    }
  }

  _Json _config(SharedPreferences prefs) {
    final raw = prefs.getString('$_scope.config');
    return raw == null
        ? {'endpoint': '', 'models': <String>[], 'model': ''}
        : jsonDecode(raw) as _Json;
  }

  String _endpoint(Object? value) {
    final text = (value as String? ?? '').trim().replaceFirst(
      RegExp(r'/+$'),
      '',
    );
    final uri = Uri.tryParse(text);
    if (text.length > 2048 ||
        uri == null ||
        !['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw StateError(
        '请填写有效的 HTTP(S) 模型 API 基础地址，例如 http://127.0.0.1:11434/v1',
      );
    }
    return uri.toString();
  }

  static String _keyName(String scope, _Json config) {
    final binding = jsonEncode([
      scope,
      config['endpoint'],
      config['credential'],
    ]);
    return 'ssh-playground-${sha256.convert(utf8.encode(binding))}';
  }

  Future<String> _key(_Json saved, String endpoint, String? entered) async {
    if (entered != null) {
      if (entered.length > 4096 || entered.contains(RegExp(r'[\r\n]'))) {
        throw StateError('请检查模型 API Key');
      }
      return entered;
    }
    if (saved['credential'] == null || saved['endpoint'] != endpoint) return '';
    final value = await _secureStorage.read(key: _keyName(_scope, saved));
    if (value == null) throw StateError('找不到已保存的模型 API Key，请重新配置');
    return value;
  }

  Future<bool> _saveConfig(SharedPreferences prefs, _Json data) async {
    final endpoint = _endpoint(data['endpoint']);
    final model = (data['model'] as String).trim();
    final models = (data['models'] as List? ?? [model]).cast<String>().toSet();
    if (!models.contains(model) ||
        models.length > 500 ||
        models.any((m) => m.isEmpty || m.length > 200 || m.trim() != m)) {
      throw StateError('请填写有效的模型 ID');
    }
    final saved = _config(prefs);
    final entered = (data['key'] as String?)?.trim();
    final next = <String, dynamic>{
      'endpoint': endpoint,
      'model': model,
      'models': models.toList(),
      if (entered == null &&
          saved['endpoint'] == endpoint &&
          saved['credential'] != null)
        'credential': saved['credential'],
    };
    final replace = entered != null && entered.isNotEmpty;
    if (replace) {
      final key = await _key(saved, endpoint, entered);
      next['credential'] = SshProfile._newId();
      await _secureStorage.write(key: _keyName(_scope, next), value: key);
    }
    try {
      if (!await prefs.setString('$_scope.config', jsonEncode(next))) {
        throw StateError('模型配置保存失败');
      }
    } catch (_) {
      if (replace) await _secureStorage.delete(key: _keyName(_scope, next));
      rethrow;
    }
    if (saved['credential'] != null &&
        saved['credential'] != next['credential']) {
      await _secureStorage.delete(key: _keyName(_scope, saved));
    }
    return true;
  }

  Future<dynamic> call(Map<String, Object?> data) async {
    final prefs = await SharedPreferences.getInstance();
    final prefix = '$_scope.session.';
    final id = data['id'];
    String sessionKey() {
      if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id)) {
        throw StateError('无效的会话 ID');
      }
      return '$prefix$id';
    }

    switch (data['op']) {
      case 'playground_config':
        final config = _config(prefs);
        final hasKey = config.remove('credential') != null;
        return {...config, 'hasKey': hasKey, 'desktopDiagnostics': true};
      case 'playground_save_config':
        return _saveConfig(prefs, data);
      case 'playground_models':
        final endpoint = _endpoint(data['endpoint']);
        final key = await _key(
          _config(prefs),
          endpoint,
          data['key'] as String?,
        );
        final request = _SshModelHttp(api);
        try {
          return await request
              .models(endpoint, key)
              .timeout(const Duration(seconds: 25));
        } finally {
          request.close();
        }
      case 'playground_save_session':
        final title = (data['title'] as String).trim();
        final messages = (data['messages'] as List).cast<_Json>();
        if (title.isEmpty ||
            title.runes.length > 120 ||
            messages.length > 24 ||
            messages.any(
              (m) =>
                  !['user', 'assistant'].contains(m['role']) ||
                  m['text'] is! String ||
                  (m['text'] as String).trim().isEmpty,
            ) ||
            utf8.encode(messages.map((m) => m['text']).join()).length > 65536) {
          throw StateError('会话内容超出限制');
        }
        final row = jsonEncode({
          'id': id,
          'title': title,
          'messages': messages,
          'updated': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        });
        if (!await prefs.setString(sessionKey(), row)) {
          throw StateError('会话保存失败');
        }
        return true;
      case 'playground_session':
        final raw = prefs.getString(sessionKey());
        if (raw == null) throw StateError('会话不存在');
        return jsonDecode(raw);
      case 'playground_sessions':
        final rows = [
          for (final name in prefs.getKeys().where((k) => k.startsWith(prefix)))
            jsonDecode(prefs.getString(name)!) as _Json..remove('messages'),
        ]..sort((a, b) => (b['updated'] as int).compareTo(a['updated']));
        return rows.take(50).toList();
      case 'playground_delete_session':
        return prefs.remove(sessionKey());
      default:
        throw UnsupportedError('SSH Playground: ${data['op']}');
    }
  }

  PlaygroundStream stream({Future<bool> Function(String path)? confirmRead}) =>
      _SshPlaygroundStream(this, confirmRead);
}

/// One proxy per request group so Stop never closes the user's SSH client.
/// Keep the model URL intact for Host, TLS verification and remote DNS.
class _SshModelHttp {
  _SshModelHttp(ServerApi api) {
    proxy = BrowserProxyServer(api, onError: (message) => error = message);
  }

  late final BrowserProxyServer proxy;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  String? error;
  bool closed = false;
  late final Future<void> _ready = _start();

  Future<void> _start() async {
    await proxy.start(http: true);
    if (closed) throw StateError('已停止');
    client.findProxy = (_) => 'PROXY 127.0.0.1:${proxy.port}';
    client.addProxyCredentials(
      '127.0.0.1',
      proxy.port,
      proxy.realm,
      HttpClientBasicCredentials('browser', proxy.password),
    );
  }

  void close() {
    if (closed) return;
    closed = true;
    client.close(force: true);
    unawaited(proxy.close());
  }

  Future<HttpClientResponse> request(
    String url,
    String key, [
    _Json? body,
  ]) async {
    if (closed) throw StateError('已停止');
    await _ready;
    error = null;
    try {
      final req = await client.openUrl(
        body == null ? 'GET' : 'POST',
        Uri.parse(url),
      );
      req.followRedirects = false;
      req.headers.set(
        HttpHeaders.acceptHeader,
        body == null
            ? 'application/json'
            : 'text/event-stream, application/json',
      );
      if (key.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      }
      if (body != null) {
        final bytes = utf8.encode(jsonEncode(body));
        req.headers.contentType = ContentType.json;
        req.contentLength = bytes.length;
        req.add(bytes);
      }
      return await req.close();
    } on HandshakeException {
      throw StateError('无法与模型服务建立 HTTPS 连接，请检查域名和证书');
    } catch (_) {
      if (error != null) throw StateError(error!);
      rethrow;
    }
  }

  void check(HttpClientResponse response) {
    final status = response.statusCode;
    if (status == 200) return;
    if (error != null) throw StateError(error!);
    if (status == 401 || status == 403) {
      throw StateError('模型服务拒绝访问（HTTP $status），请检查 API Key');
    }
    throw StateError('模型请求失败（HTTP $status），请检查模型服务地址和模型 ID');
  }

  Future<_Json> models(String endpoint, String key) async {
    final response = await request('$endpoint/models', key);
    check(response);
    final body = await _json(response);
    final list = body is List
        ? body
        : body is Map
        ? body['data'] ?? body['models']
        : null;
    final ids = <String>{};
    if (list is List) {
      for (final row in list) {
        final id = row is Map ? row['id'] ?? row['name'] : row;
        if (id is String && id.trim().isNotEmpty && id.length <= 200) {
          ids.add(id.trim());
        }
        if (ids.length == 500) break;
      }
    }
    if (ids.isEmpty) throw StateError('模型列表为空');
    return {'models': ids.toList()};
  }

  static Future<dynamic> _json(HttpClientResponse response) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 4 * 1024 * 1024) {
        throw StateError('模型响应过大');
      }
      bytes.add(chunk);
    }
    return jsonDecode(utf8.decode(bytes.takeBytes()));
  }
}

class _SshPlaygroundStream implements PlaygroundStream {
  _SshPlaygroundStream(this.workspace, this.confirmRead)
    : http = _SshModelHttp(workspace.api);
  final SshPlayground workspace;
  final _SshModelHttp http;
  final Future<bool> Function(String path)? confirmRead;
  final _stop = Completer<void>();

  @override
  bool get stopped => _stop.isCompleted;

  @override
  void close() {
    if (stopped) return;
    _stop.complete();
    http.close();
  }

  void _checkActive() {
    if (stopped) throw StateError('已停止');
  }

  @override
  Future<_Json> read(_Json body, void Function(_Json) update) {
    _checkActive();
    return Future.any<_Json>([
      _run(body, update),
      _stop.future.then<_Json>((_) => throw StateError('已停止')),
    ]).timeout(
      const Duration(minutes: 10),
      onTimeout: () {
        http.close();
        throw StateError('模型请求超时，请稍后重试');
      },
    );
  }

  Future<_Json> _run(_Json body, void Function(_Json) update) async {
    final prefs = await SharedPreferences.getInstance();
    final saved = workspace._config(prefs);
    final model = body['model'];
    if (!(saved['models'] as List).contains(model)) {
      throw StateError('请先在「模型配置」中选择模型');
    }
    final endpoint = workspace._endpoint(saved['endpoint']);
    final key = await workspace._key(saved, endpoint, null);
    final history = (body['messages'] as List).cast<_Json>();
    final messages = <_Json>[
      {
        'role': 'system',
        'content': '你是星巡 AI 运维助手。用中文回答。只依据实际工具结果描述 SSH 服务器状态，不要编造。工作区根目录是 /。非预设命令须由用户手动执行，不得声称已经完成。',
      },
      for (final m in history) {'role': m['role'], 'content': m['text']},
    ];
    var diagnostics =
        body['desktop_diagnostics'] == true && body['summarize'] != true;
    var calls = 0;
    final elapsed = Stopwatch()..start();
    int input = 0, output = 0;
    while (true) {
      _checkActive();
      final payload = <String, dynamic>{
        'model': model,
        'messages': messages,
        'stream': true,
        if (diagnostics && calls < 16) 'tools': _tools,
      };
      final response = await http.request(
        '$endpoint/chat/completions',
        key,
        payload,
      );
      // Some compatible text-only endpoints reject the optional tools schema.
      if (diagnostics &&
          calls == 0 &&
          [400, 422].contains(response.statusCode)) {
        await response.drain<void>();
        diagnostics = false;
        continue;
      }
      http.check(response);
      _checkActive();
      update({'type': 'begin'});
      final text = StringBuffer();
      final pending = <int, _Json>{};
      await for (final chunk in _chunks(response)) {
        _checkActive();
        if (chunk['error'] != null) throw StateError('模型调用失败，请检查模型配置');
        final usage = chunk['usage'];
        if (usage is Map) {
          input += (usage['prompt_tokens'] as int?) ?? 0;
          output += (usage['completion_tokens'] as int?) ?? 0;
        }
        final choices = chunk['choices'] as List?;
        if (choices == null || choices.isEmpty) continue;
        final choice = choices.first;
        final delta = choice['delta'] ?? choice['message'];
        if (delta is! Map) continue;
        if (delta['reasoning_content'] case final String thinking) {
          update({'type': 'thinking', 'text': thinking});
        }
        if (delta['content'] case final String part) {
          text.write(part);
          update({'type': 'delta', 'text': part});
        }
        for (final (i, item) in (delta['tool_calls'] as List? ?? []).indexed) {
          final index = item['index'] as int? ?? i;
          final tool = pending.putIfAbsent(
            index,
            () => {
              'type': 'function',
              'id': 'call_${calls}_$index',
              'function': <String, dynamic>{'name': '', 'arguments': ''},
            },
          );
          if (item['id'] != null) tool['id'] = item['id'];
          final function = item['function'];
          if (function is Map) {
            for (final field in ['name', 'arguments']) {
              tool['function'][field] += function[field] ?? '';
            }
          }
        }
      }
      _checkActive();
      if (pending.isEmpty) {
        final reply = text.toString().trim();
        if (reply.isEmpty) throw StateError('模型没有返回文本，请检查模型配置');
        final done = <String, dynamic>{
          'type': 'done',
          'text': reply,
          'meta': {
            'completed': DateTime.now().millisecondsSinceEpoch,
            'elapsed': elapsed.elapsedMilliseconds,
            if (input + output > 0) ...{'input': input, 'output': output},
          },
        };
        update(done);
        return done;
      }
      if (!diagnostics || calls + pending.length > 16) {
        throw StateError('模型工具请求超出限制');
      }
      messages.add({
        'role': 'assistant',
        'content': text.toString(),
        'tool_calls': pending.values.toList(),
      });
      for (final tool in pending.values) {
        _checkActive();
        calls++;
        final function = tool['function'];
        dynamic result;
        try {
          final raw = (function['arguments'] as String).trim();
          final args = raw.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(raw) as _Json;
          result = await _tool(function['name'], args, update);
        } catch (error) {
          result = {'error': error.toString()};
        }
        messages.add({
          'role': 'tool',
          'tool_call_id': tool['id'],
          'content': jsonEncode(result),
        });
      }
    }
  }

  // Accept both OpenAI-style SSE and endpoints returning a single completion.
  Stream<_Json> _chunks(HttpClientResponse response) async* {
    if (response.headers.contentType?.mimeType == 'application/json') {
      yield await _SshModelHttp._json(response) as _Json;
      return;
    }
    var finished = false, received = 0;
    final bytes = response.map((chunk) {
      received += chunk.length;
      if (received > 4 * 1024 * 1024) throw StateError('模型响应过大');
      return chunk;
    });
    await for (final line
        in utf8.decoder.bind(bytes).transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data == '[DONE]') return;
      if (data.isEmpty) continue;
      final event = jsonDecode(data) as _Json;
      final choices = event['choices'] as List?;
      if (choices != null &&
          choices.isNotEmpty &&
          choices.first['finish_reason'] != null) {
        finished = true;
      }
      yield event;
    }
    if (!finished) throw const FormatException('回复传输中断');
  }

  // Only these fixed reports may run without the user's command button.
  static const _reports = {
    'nvidia-smi',
    'docker ps -a --filter status=exited',
    'df -h',
    'uptime',
    'free -h',
    'uname -a',
    'date',
    'pwd',
  };
  static final _tools = [
    for (final (name, description, arg) in [
      ('server_status', '读取服务器负载、内存、磁盘和主机状态', ''),
      ('list_directory', '列出服务器目录，工作区根目录为 /', 'path'),
      ('navigate_directory', '检查目录并在客户端定位目录树', 'path'),
      ('read_text_file', '经用户授权后读取指定的文本文件，每次最多 8000 字符', 'path'),
      (
        'run_command',
        '预设只读诊断：${_reports.join('、')}。其他命令只展示给用户手动执行。',
        'command',
      ),
    ])
      {
        'type': 'function',
        'function': {
          'name': name,
          'description': description,
          'parameters': {
            'type': 'object',
            'properties': {
              if (arg.isNotEmpty) arg: {'type': 'string'},
              if (name == 'read_text_file')
                'offset': {'type': 'integer', 'minimum': 0}
              else if (arg == 'path')
                'after': {
                  'type': 'string',
                  'description': '继续列出上一页 next 之后的条目',
                },
            },
            'required': [if (arg.isNotEmpty) arg],
          },
        },
      },
  ];

  Future<dynamic> _tool(
    String name,
    _Json args,
    void Function(_Json) update,
  ) async {
    final api = workspace.api;
    if (name == 'server_status') {
      update({'type': 'tool', 'name': '读取服务器状态'});
      return api.call({'op': 'serverstatus'});
    }
    if (name == 'run_command') {
      final command = (args['command'] as String).trim();
      if (command.isEmpty || command.length > 16000) {
        throw StateError('命令为空或过长');
      }
      if (!_reports.contains(command)) {
        update({'type': 'tool', 'command': command});
        return '命令已展示，等待用户手动执行。';
      }
      update({'type': 'tool', 'name': '执行诊断', 'detail': command});
      final result = await api.call({'op': 'shell', 'command': command});
      _checkActive();
      final detail = String.fromCharCodes(
        [
          result['stdout'],
          result['stderr'],
        ].whereType<String>().join('\n').runes.take(8000),
      );
      update({
        'type': 'tool',
        'name': result['code'] == 0 ? '诊断完成' : '诊断失败',
        'detail': detail,
      });
      return {'code': result['code'], 'output': detail};
    }
    if (![
      'list_directory',
      'navigate_directory',
      'read_text_file',
    ].contains(name)) {
      throw StateError('不支持的工具');
    }
    final path = (args['path'] as String)
        .replaceFirst(RegExp(r'^~(?=/|$)'), '')
        .split('/')
        .where((p) => p.isNotEmpty && p != '.')
        .join('/');
    final offset = args['offset'] as int? ?? 0;
    if (offset < 0 ||
        path.split('/').contains('..') ||
        path.contains(RegExp(r'[\x00-\x1f]'))) {
      throw StateError('无效的文件路径或偏移');
    }
    if (name == 'read_text_file') {
      if (path.isEmpty ||
          confirmRead == null ||
          !await confirmRead!('/$path')) {
        return {'error': '未授权读取文件'};
      }
      _checkActive();
      update({'type': 'tool', 'name': '读取文件', 'detail': '/$path'});
      final file = await api.call({
        'op': 'read',
        'path': path,
        'max_bytes': 4 * 1024 * 1024,
      });
      final chars = utf8
          .decode(base64Decode(file['data']))
          .runes
          .skip(offset)
          .take(8001)
          .toList();
      return {
        'text': String.fromCharCodes(chars.take(8000)),
        'more': chars.length > 8000,
      };
    }
    final row = await api.call({
      'op': 'home',
      'path': path.isEmpty ? '.' : path,
      'hide_hidden': true,
      if (args['after'] is String) 'after': args['after'],
    });
    _checkActive();
    update({'type': 'tool', 'name': '目录树已同步', 'directory': path});
    final entries = row['entries'] as List;
    final next = entries.length > 100 ? entries[99]['name'] : row['next'];
    return {
      'entries': entries.take(100).toList(),
      'more': next != null,
      'next': ?next,
    };
  }
}
