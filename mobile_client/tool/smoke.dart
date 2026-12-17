import 'dart:async';
import 'dart:io';

import 'package:xingxun_mobile/api.dart';
import 'package:xingxun_mobile/network_traffic.dart';

Future<void> checkTerminal(ServerApi api, {required bool disconnect}) async {
  const timeout = Duration(seconds: 15);
  final terminal = TerminalSession(api);
  final connected = Completer<void>();
  final initial = Completer<void>();
  final resized = Completer<void>();
  final output = StringBuffer();
  final done = terminal.run(
    columns: 98,
    rows: 27,
    onConnected: connected.complete,
    onOutput: (text) {
      output.write(text);
      final transcript = output.toString();
      if (!initial.isCompleted && transcript.contains('PTY:mobile:27 98')) {
        initial.complete();
      }
      if (!resized.isCompleted && transcript.contains('PTY:mobile:32 72')) {
        resized.complete();
      }
    },
  );
  Future<void> waitFor(Completer<void> event) => Future.any<void>([
    event.future,
    done.then<void>((code) => throw StateError('Early PTY exit: $code')),
  ]).timeout(timeout);

  try {
    await waitFor(connected);
    // Only real output includes the expanded variable and measured dimensions.
    const probe = "printf 'PTY:%s:' \$marker; stty size\r";
    terminal.input('marker=mobile; $probe');
    await waitFor(initial);
    terminal.resize(72, 32);
    terminal.input(probe);
    await waitFor(resized);
    if (disconnect) {
      terminal.close();
      await done.timeout(timeout);
    } else {
      terminal.input('exit 7\r');
      final code = await done.timeout(timeout);
      // The server may report unknown status if PTY EOF wins the waitpid race.
      assert(code == 7 || code == null, 'Unexpected PTY exit: $code');
    }
  } finally {
    terminal.close();
  }
}

Future<void> checkContainers(ServerApi api) async {
  Future<List<dynamic>> list() async =>
      await api.call({'op': 'docker', 'action': 'containers'}) as List;

  final row = (await list()).single;
  final id = row['ID'] as String;
  if (id != Platform.environment['SMOKE_CONTAINER_ID'] ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) {
    throw StateError('Refusing to operate on a non-test container');
  }
  assert(row['Names'] == 'sample' && row['State'] == 'running');
  Future<dynamic> act(String action) =>
      api.call({'op': 'docker', 'action': action, 'id': id});

  // A stale list must not allow forced removal of a running container.
  try {
    await act('remove');
    throw StateError('Unexpectedly removed a running container');
  } on StateError catch (e) {
    if (e.message != 'container is running') rethrow;
  }
  for (final (action, expected) in [
    ('stop', 'exited'),
    ('start', 'running'),
    ('stop', 'exited'),
    ('remove', null),
  ]) {
    final reply = await act(action);
    assert(reply == id);
    final rows = await list();
    if (expected == null) {
      assert(rows.isEmpty);
    } else {
      assert(rows.single['ID'] == id && rows.single['State'] == expected);
    }
  }
}

Future<void> main() async {
  final tls = Platform.environment['TEST_HTTPS_URL'];
  final address = tls ?? "http://${Platform.environment['LISTEN']}";
  final key = File(Platform.environment['KEY_FILE']!).readAsStringSync();
  Future<void> checkStrictTrust() async {
    final strict = ServerApi(address, key);
    try {
      await strict.call({'op': 'page', 'path': '.'});
      throw StateError('Default session accepted a self-signed certificate');
    } on StateError catch (error) {
      if (!error.message.contains('证书')) rethrow;
    } finally {
      strict.close();
    }
  }

  if (tls != null) await checkStrictTrust();
  final api = ServerApi(address, key, allowInvalidCertificate: tls != null);
  final stream = PlaygroundStream(api);
  try {
    final r = await api.call({'op': 'shell', 'command': 'printf mobile'});
    assert(r['stdout'] == 'mobile' && r['code'] == 0);
    await checkContainers(api);
    await checkTerminal(api, disconnect: true);
    await checkTerminal(api, disconnect: false);
    if (Platform.isLinux) {
      final status = await api.call({'op': 'serverstatus'});
      assert(status['host'] != null);
      final result = await api.call({'op': 'shell', 'command': trafficCommand});
      assert(result['code'] == 0 && result['timed_out'] == false);
      final snapshot = TrafficSnapshot.parse(result['stdout']);
      assert(snapshot.interfaces.isNotEmpty);
    }
    await api.call({
      'op': 'playground_save_config',
      'endpoint': 'https://example.com/v1',
      'key': 'demo',
      'model': 'demo',
      'models': ['demo'],
    });
    final events = <String>[];
    final done = await stream.read({
      'desktop_diagnostics': true,
      'messages': [
        {'role': 'user', 'text': 'test'},
      ],
    }, (e) => events.add(e['type']));
    assert(events.join(',') == 'begin,delta,done' && done['text'] == 'ok');
    stdout.writeln('Mobile API smoke test passed');
  } finally {
    stream.close();
    api.close();
  }
  if (tls != null) {
    await checkStrictTrust();
    stdout.writeln('Passed self-signed HTTPS and WSS, strict trust restored.');
  }
}
