part of 'main.dart';

class _SshWorkspace extends ServerApi {
  _SshWorkspace(ServerProfile profile, this.client)
    : super._(profile, const []);
  final ssh.SSHClient client;
  final history = <String, Map<String, dynamic>>{};
  static final _script = rootBundle.loadString('assets/ssh/workspace.py');

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    if (prefix == '/history') {
      if (operation['op'] == 'list') {
        return history.values.toList().reversed.toList();
      }
      final row = Map<String, dynamic>.from(operation['record'] as Map);
      history[row['rid'] as String] = row;
      if (history.length > 200) history.remove(history.keys.first);
      return {};
    }
    if (prefix.isNotEmpty) throw UnsupportedError('SSH: $prefix');
    final script = await _script;
    // Only the bundled program goes into the exec command. User data travels
    // over stdin so it never becomes shell syntax or a process argument.
    final encoded = base64Encode(utf8.encode(script));
    final session = await client.execute(
      'python3 -I -c "import base64;exec(base64.b64decode(\'$encoded\'))"',
    );
    try {
      final output = Future.wait([
        for (final stream in [session.stdout, session.stderr])
          const Utf8Decoder(allowMalformed: true).bind(stream).join(),
      ], eagerError: true);
      session.write(utf8.encode('${jsonEncode(operation)}\n'));
      final streams = await output;
      await session.done;
      if (session.exitCode != 0) {
        throw StateError(
          streams.last.trim().isEmpty
              ? 'SSH exit ${session.exitCode}'
              : streams.last.trim(),
        );
      }
      return jsonDecode(streams.first);
    } finally {
      session.close();
    }
  }

  @override
  void close() {
    client.close();
    super.close();
  }
}
