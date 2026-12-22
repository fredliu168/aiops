import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/local_mcp.dart';

void main() {
  const key = 'test-0123456789abcdef0123456789abcdef';
  const viewer = LocalMcpTarget('ro', 'Reader', writable: false);
  const editor = LocalMcpTarget('rw', 'Editor', writable: true);
  late LocalMcpServer server;
  late HttpClient client;
  late List<LocalMcpTarget> targets;
  late Future<bool> Function() approve;
  late List<String> prompts;
  late List<McpParams> calls;
  setUp(() async {
    targets = [viewer];
    approve = () async => false;
    prompts = [];
    calls = [];
    server = LocalMcpServer(
      targets: () => targets,
      confirm: (target, name, args) async {
        prompts.add('${target.id}/$name');
        return await approve();
      },
      execute: (target, op, valid) async {
        expect(valid(), isTrue);
        calls.add(op);
        if (op['op'] == 'read') {
          return {'data': base64Encode(utf8.encode('hello'))};
        }
        return {'target': target.id};
      },
    );
    await server.start(key, port: 0);
    client = HttpClient()..findProxy = (_) => 'DIRECT';
  });
  tearDown(() async {
    client.close(force: true);
    await server.stop();
  });
  Future<(int, dynamic)> request(
    String method, {
    McpParams params = const {},
    String token = key,
    String? origin,
    String? host,
    bool notification = false,
    String verb = 'POST',
    String? version,
    String? raw,
  }) async {
    final req = await client.openUrl(verb, Uri.parse(server.endpoint));
    req.headers.contentType = ContentType.json;
    req.headers.set('Accept', 'application/json, text/event-stream');
    if (token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
    if (origin != null) req.headers.set('Origin', origin);
    if (host != null) req.headers.set('Host', host);
    if (version != null) req.headers.set('MCP-Protocol-Version', version);
    if (verb == 'POST') {
      req.write(
        raw ??
            jsonEncode({
              'jsonrpc': '2.0',
              if (!notification) 'id': 3,
              'method': method,
              'params': params,
            }),
      );
    }
    final res = await req.close();
    final text = await utf8.decoder.bind(res).join();
    return (res.statusCode, text.isEmpty ? null : jsonDecode(text));
  }

  Future<McpParams> call(String name, [McpParams args = const {}]) async {
    final (status, data) = await request(
      'tools/call',
      params: {'name': name, 'arguments': args},
    );
    expect(status, 200);
    expect(data['id'], 3);
    return data['result'];
  }

  test(
    'loopback HTTP requires the local key, origin, host and supported protocol',
    () async {
      expect(server.endpoint, startsWith('http://127.0.0.1:'));
      expect((await request('initialize', token: '')).$1, 401);
      expect((await request('initialize', token: 'bad')).$1, 401);
      expect(
        (await request('initialize', origin: 'https://example.org')).$1,
        403,
      );
      expect((await request('initialize', host: 'example.org')).$1, 403);
      expect((await request('initialize', version: 'unknown')).$1, 400);
      expect((await request('initialize', verb: 'GET')).$1, 405);
      expect((await request('initialize', raw: '{')).$1, 400);
      final (status, data) = await request(
        'initialize',
        params: {'protocolVersion': '2025-03-26'},
      );
      expect(status, 200);
      expect(data['result']['protocolVersion'], '2025-03-26');
      expect(
        (await request('notifications/initialized', notification: true)).$1,
        202,
      );
      expect((await request('unknown')).$2['error']['code'], -32601);
      final url = server.endpoint;
      server.setToken('$key-rotated');
      expect((await request('ping')).$1, 401);
      expect((await request('ping', token: '$key-rotated')).$1, 200);
      await server.stop();
      expect(server.running, isFalse);
      await expectLater(
        client.getUrl(Uri.parse(url)),
        throwsA(isA<SocketException>()),
      );
    },
  );

  test(
    'only selected servers are listed, read-only grants cannot dispatch writes',
    () async {
      final listed = await call('list_servers');
      expect(jsonDecode(listed['content'][0]['text']), [
        {'id': 'ro', 'label': 'Reader', 'mode': 'read-only'},
      ]);
      final tools = (await request('tools/list')).$2['result']['tools'] as List;
      expect(tools.map((t) => t['name']), isNot(contains('execute_command')));
      expect(
        (await call('server_status', {'server_id': 'hidden'}))['isError'],
        true,
      );
      targets.add(editor);
      expect(
        (await call('execute_command', {
          'server_id': 'ro',
          'command': 'whoami',
        }))['isError'],
        true,
      );
      expect(
        (await call('list_directory', {
          'server_id': 'ro',
          'path': '/',
          'op': 'shell',
        }))['isError'],
        true,
      );
      expect(
        (await call('delete_file', {
          'server_id': 'rw',
          'path': '../test',
        }))['isError'],
        true,
      );
      expect(
        (await call('docker_container', {
          'server_id': 'rw',
          'id': '0123456789ab',
          'action': 'remove',
        }))['isError'],
        true,
      );
      expect(calls, isEmpty);
      expect(prompts, isEmpty);
      for (final name in [
        'server_status',
        'nginx_info',
        'docker_containers',
        'docker_images',
      ]) {
        expect((await call(name, {'server_id': 'ro'}))['isError'], false);
      }
      await call('list_directory', {
        'server_id': 'ro',
        'path': '/etc',
        'after': 'a',
      });
      expect(calls, [
        {'op': 'serverstatus'},
        {'op': 'nginxinfo'},
        {'op': 'docker', 'action': 'containers'},
        {'op': 'docker', 'action': 'images'},
        {'op': 'page', 'path': 'etc', 'after': 'a'},
      ]);
      targets.clear();
      expect((await call('list_servers'))['content'][0]['text'], '[]');
    },
  );

  test('file contents, file writes, commands and service changes require individual approval', () async {
    targets.add(editor);
    const operations = {
      'read_file': {'server_id': 'ro', 'path': '/etc/test'},
      'write_file': {'server_id': 'rw', 'path': 'a', 'text': 'hello'},
      'delete_file': {'server_id': 'rw', 'path': 'a'},
      'execute_command': {'server_id': 'rw', 'command': 'whoami'},
      'nginx_reload': {'server_id': 'rw', 'root': '/etc/nginx'},
      'docker_container': {
        'server_id': 'rw',
        'action': 'stop',
        'id': '0123456789ab',
      },
    };
    for (final entry in operations.entries) {
      expect((await call(entry.key, entry.value))['isError'], true);
    }
    expect(calls, isEmpty);
    approve = () async => true;
    for (final entry in operations.entries) {
      final result = await call(entry.key, entry.value);
      expect(result['isError'], false);
      if (entry.key == 'read_file') {
        final body = jsonDecode(result['content'][0]['text']);
        expect(body['text'], 'hello');
        expect(body['sha256'], hasLength(64));
      }
    }
    expect(prompts, hasLength(operations.length * 2));
    expect(calls, [
      {'op': 'read', 'path': 'etc/test', 'max_bytes': 1048576},
      {'op': 'upload', 'path': 'a', 'data': 'aGVsbG8='},
      {'op': 'delete', 'path': 'a'},
      {'op': 'shell', 'command': 'whoami'},
      {'op': 'nginxcheck', 'root': 'etc/nginx', 'reload': true},
      {'op': 'docker', 'action': 'stop', 'id': '0123456789ab'},
    ]);
    await call('write_file', {
      ...operations['write_file']!,
      'sha256': 'a' * 64,
    });
    expect(calls.last['op'], 'save');
    expect(calls.last['original'], 'a' * 64);
  });

  test(
    'notifications never execute, revoking access cancels pending approvals',
    () async {
      targets.add(editor);
      final pending = Completer<bool>(), started = Completer<void>();
      approve = () {
        started.complete();
        return pending.future;
      };
      const params = {
        'name': 'execute_command',
        'arguments': {'server_id': 'rw', 'command': 'whoami'},
      };
      expect(
        (await request('tools/call', params: params, notification: true)).$1,
        202,
      );
      expect(prompts, isEmpty);
      final res = request('tools/call', params: params);
      await started.future;
      server.invalidate();
      pending.complete(true);
      expect((await res).$1, 403);
      expect(calls, isEmpty);
    },
  );
}
