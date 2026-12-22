import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart' as ssh;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

typedef Json = Map<String, dynamic>;

class _Workspace extends ServerApi implements SshBrowserTransport {
  _Workspace(this.port)
    : super(
        const ServerProfile(
          id: 'ssh',
          name: 'test',
          origin: 'ssh://dev@ssh.test:22',
        ),
        '11' * 32,
      );
  final int port;
  final targets = <(String, int)>[];
  final operations = <Map<String, Object?>>[];
  bool closed = false;

  @override
  Future<ssh.SSHSocket> openBrowserChannel(String host, int port) {
    targets.add((host, port));
    return ssh.SSHSocket.connect('127.0.0.1', this.port);
  }

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    operations.add(op);
    return switch (op['op']) {
      'serverstatus' => {'host': 'ssh.test'},
      'shell' => {'code': 0, 'stdout': 'disk report'},
      'home' => {
        'entries': [
          {'name': 'foo.txt'},
        ],
      },
      'read' => {'data': base64Encode(utf8.encode('许可的文件内容'))},
      _ => throw StateError('Unexpected SSH operation $op'),
    };
  }

  @override
  void close() {
    closed = true;
    super.close();
  }
}

const config = {
  'op': 'playground_save_config',
  'endpoint': 'http://model.test:8080/v1/',
  'model': 'local',
  'models': ['local', 'other'],
};
const prompt = {
  'model': 'local',
  'desktop_diagnostics': true,
  'messages': [
    {'role': 'user', 'text': '检查服务器'},
  ],
};

Future<void> reply(
  HttpRequest request,
  List<Json> chunks, {
  bool done = true,
}) async {
  final response = request.response;
  response.headers.contentType = ContentType(
    'text',
    'event-stream',
    charset: 'utf-8',
  );
  for (final chunk in chunks) {
    response.write('data: ${jsonEncode(chunk)}\n\n');
    await response.flush();
  }
  if (done) response.write('data: [DONE]\n\n');
  await response.close();
}

Json delta(Json content) => {
  'choices': [
    {'delta': content},
  ],
};

void main() {
  late HttpServer server;
  late _Workspace api;
  late SshPlayground pg;
  late SshPlayground another;
  const storage = FlutterSecureStorage();

  // Widget tests install a 400-only HTTP client. Exercise the real loopback proxy.
  setUpAll(() {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    api = _Workspace(server.port);
    pg = SshPlayground(api, 'one');
    another = SshPlayground(api, 'two');
  });
  tearDown(() async {
    expect(api.closed, isFalse);
    api.close();
    await server.close(force: true);
  });

  test('配置独立保存，密钥仅由相同连接和端点复用，列表通过 SSH 加载', () async {
    final credentials = <String?>[];
    server.listen((req) async {
      credentials.add(req.headers.value('authorization'));
      expect(req.headers.value('proxy-authorization'), isNull);
      expect(req.uri.path, '/v1/models');
      req.response.write(
        jsonEncode({
          'data': [
            {'id': 'local'},
            'local',
            {'name': 'other'},
          ],
        }),
      );
      await req.response.close();
    });
    await pg.call({...config, 'key': 'model-secret'});
    await pg.call(config);
    final saved = await SshPlayground(
      api,
      'one',
    ).call({'op': 'playground_config'});
    expect(saved['hasKey'], isTrue);
    expect(jsonEncode(saved), isNot(contains('model-secret')));
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getKeys().map(prefs.get).join(),
      isNot(contains('model-secret')),
    );
    expect((await storage.readAll()).values.single, 'model-secret');
    expect((await another.call({'op': 'playground_config'}))['model'], '');
    expect(api.targets, isEmpty);
    for (final (workspace, host) in [
      (pg, 'model'),
      (pg, 'changed'),
      (another, 'model'),
    ]) {
      final result = await workspace.call({
        'op': 'playground_models',
        'endpoint': 'http://$host.test:8080/v1',
      });
      expect(result['models'], ['local', 'other']);
    }
    expect(credentials, ['Bearer model-secret', null, null]);
    expect(api.targets, [
      ('model.test', 8080),
      ('changed.test', 8080),
      ('model.test', 8080),
    ]);
    await pg.call({...config, 'endpoint': 'https://changed.test/v1'});
    expect(await storage.readAll(), isEmpty);
    await expectLater(
      pg.call({...config, 'endpoint': 'ssh://invalid'}),
      throwsStateError,
    );
  });

  test('历史按 SSH 连接隔离，支持重开、覆盖、删除，不请求服务器', () async {
    final row = {'id': 's1', 'title': '问答', 'messages': prompt['messages']};
    await pg.call({'op': 'playground_save_session', ...row});
    await pg.call({'op': 'playground_save_session', ...row, 'title': '更新'});
    final rows = await SshPlayground(
      api,
      'one',
    ).call({'op': 'playground_sessions'});
    expect(rows.single['title'], '更新');
    expect(rows.single.containsKey('messages'), isFalse);
    expect(await another.call({'op': 'playground_sessions'}), isEmpty);
    const get = {'op': 'playground_session', 'id': 's1'};
    expect((await pg.call(get))['messages'], prompt['messages']);
    await expectLater(another.call(get), throwsStateError);
    await pg.call({'op': 'playground_delete_session', 'id': 's1'});
    await expectLater(pg.call(get), throwsStateError);
    expect(api.targets, isEmpty);
    expect(api.operations, isEmpty);
  });

  testWidgets('更换 SSH 密码保留 Playground，确认删除连接后清理配置、历史和密钥', (tester) async {
    late SshProfile saved;
    Future<void> edit(int index) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SshDialog(
              key: UniqueKey(),
              initialIndex: index,
              onSaved: (profiles) {
                if (profiles.isNotEmpty) saved = profiles.single;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tap(String text) async {
      await tester.tap(find.text(text).last);
      await tester.pumpAndSettle();
    }

    final fields = find.byType(TextField);
    await edit(-1);
    await tester.enterText(fields.at(1), 'ssh.test');
    await tester.enterText(fields.at(3), 'dev');
    await tester.enterText(fields.at(4), 'first');
    await tap('保存');
    final chat = SshPlayground.forProfile(api, saved);
    await chat.call({...config, 'key': 'local-secret'});
    await chat.call({
      'op': 'playground_save_session',
      'id': 's1',
      'title': 'old',
      'messages': prompt['messages'],
    });
    await edit(0);
    await tester.enterText(fields.at(4), 'second');
    await tap('保存');
    final updated = SshPlayground.forProfile(api, saved);
    expect(
      (await storage.readAll()).values,
      unorderedEquals(['second', 'local-secret']),
    );
    expect((await updated.call({'op': 'playground_config'}))['hasKey'], true);
    expect(await updated.call({'op': 'playground_sessions'}), hasLength(1));
    await edit(0);
    await tester.enterText(fields.at(1), 'other.test');
    await tap('保存');
    expect(find.textContaining('模型密钥和会话历史'), findsOneWidget);
    await tap('取消');
    expect(await updated.call({'op': 'playground_sessions'}), hasLength(1));
    await tap('删除');
    await tap('删除');
    expect(await storage.readAll(), isEmpty);
    expect(await chat.call({'op': 'playground_sessions'}), isEmpty);
    expect((await chat.call({'op': 'playground_config'}))['model'], '');
  });

  test('模型接口的重定向不会收到保存的密钥', () async {
    server.listen((req) async {
      expect(req.uri.path, '/v1/models');
      req.response.statusCode = HttpStatus.found;
      req.response.headers.set('location', 'http://other.test/v1/models');
      await req.response.close();
    });
    await pg.call({...config, 'key': 'test-key'});
    await expectLater(
      pg.call({'op': 'playground_models', 'endpoint': config['endpoint']}),
      throwsStateError,
    );
    expect(api.targets, [('model.test', 8080)]);
  });

  test('流式工具调用复用 SSH，非预设命令仅生成卡片，文件需要用户同意', () async {
    final requests = <Json>[];
    server.listen((req) async {
      expect(req.uri.path, '/v1/chat/completions');
      expect(req.headers.value('authorization'), 'Bearer test-key');
      final data = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
      requests.add(data);
      if (requests.length == 1) {
        final calls = [
          ('server_status', '{}'),
          ('run_command', '{"command":"df -h"}'),
          ('run_command', '{"command":"echo needs-approval"}'),
          ('read_text_file', '{"path":"/private"}'),
          ('navigate_directory', '{"path":"~/logs"}'),
        ];
        await reply(req, [
          delta({
            'tool_calls': [
              for (final (i, (name, args)) in calls.indexed)
                {
                  'index': i,
                  'id': 'c$i',
                  'function': {'name': name, 'arguments': args.substring(0, 1)},
                },
            ],
          }),
          delta({
            'tool_calls': [
              for (final (i, call) in calls.indexed)
                {
                  'index': i,
                  'function': {'arguments': call.$2.substring(1)},
                },
            ],
          }),
        ]);
      } else {
        await reply(req, [
          delta({'content': '检查'}),
          delta({'content': '完成'}),
          {
            'choices': [],
            'usage': {'prompt_tokens': 17, 'completion_tokens': 4},
          },
        ]);
      }
    });
    await pg.call({...config, 'key': 'test-key'});
    final paths = <String>[];
    final stream = pg.stream(
      confirmRead: (path) async {
        paths.add(path);
        return false;
      },
    );
    addTearDown(stream.close);
    final events = <Json>[];
    final result = await stream.read(prompt, events.add);
    expect(result['text'], '检查完成');
    expect(result['meta']['input'], 17);
    expect(requests.first['messages'].last['content'], '检查服务器');
    expect(requests.first['tools'], isNotEmpty);
    expect(jsonEncode(requests.last['messages']), contains('disk report'));
    expect(events.any((e) => e['command'] == 'echo needs-approval'), isTrue);
    expect(events.any((e) => e['directory'] == 'logs'), isTrue);
    expect(paths, ['/private']);
    expect(api.operations.map((o) => o['op']), [
      'serverstatus',
      'shell',
      'home',
    ]);
    expect(api.operations[1]['command'], 'df -h');
  });

  test('兼容不支持工具且仅返回 JSON 的模型，摘要不提供工具', () async {
    int count = 0;
    server.listen((req) async {
      final payload = jsonDecode(await utf8.decoder.bind(req).join());
      if (count++ == 0) {
        expect(payload['tools'], isNotEmpty);
        req.response.statusCode = 400;
      } else {
        expect(payload.containsKey('tools'), isFalse);
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'OK'},
              },
            ],
          }),
        );
      }
      await req.response.close();
    });
    await pg.call(config);
    final stream = pg.stream();
    addTearDown(stream.close);
    expect((await stream.read(prompt, (_) {}))['text'], 'OK');
    expect(
      (await stream.read({...prompt, 'summarize': true}, (_) {}))['text'],
      'OK',
    );
    expect(count, 3);
  });

  test('停止中断当前流，不关闭 SSH，未完整结束的回复不能保存', () async {
    final started = Completer<void>();
    server.listen((req) async {
      await req.drain<void>();
      if (!started.isCompleted) {
        started.complete();
      } else {
        await reply(req, [
          delta({'content': 'partial'}),
        ], done: false);
      }
    });
    await pg.call(config);
    final stream = pg.stream();
    final interrupted = expectLater(
      stream.read(prompt, (_) {}),
      throwsStateError,
    );
    await started.future.timeout(const Duration(seconds: 5));
    stream.close();
    await interrupted.timeout(const Duration(seconds: 2));
    final next = pg.stream();
    addTearDown(next.close);
    await expectLater(next.read(prompt, (_) {}), throwsFormatException);
  });
}
