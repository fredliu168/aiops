part of 'main.dart';

/// Only connection metadata and a random credential reference go into
/// preferences. Different profiles can independently remember the same login.
class SshProfile {
  const SshProfile({
    required this.name,
    required this.host,
    required this.port,
    required this.user,
    this.rememberPassword = true,
    this.connectOnStartup = false,
    this._credentialId,
  });

  static const _storage = 'ssh.profiles.v1';
  final String name, host, user;
  final int port;
  final bool rememberPassword, connectOnStartup;
  final String? _credentialId;

  bool get hasPassword => _credentialId != null;
  String get label => '$name  $user@$host:$port'.trim();

  bool matches(String host, int port, String user) =>
      this.host == host && this.port == port && this.user == user;

  // Bind the lookup to the actual destination too. Changing a host, port or
  // account in preferences must never redirect an existing password.
  String? get _passwordKey {
    if (!hasPassword) return null;
    final identity = jsonEncode([_credentialId, host, port, user]);
    return 'ssh-password-${sha256.convert(utf8.encode(identity))}';
  }

  Future<String?> _readPassword() async {
    final key = _passwordKey;
    return key == null ? null : _secureStorage.read(key: key);
  }

  factory SshProfile._decode(String record) {
    final data = jsonDecode(record) as Map<String, dynamic>;
    final remember = data['rememberPassword'] != false;
    final id = remember ? data['credentialId'] as String? : null;
    return SshProfile(
      name: data['name'] ?? '',
      host: data['host'],
      port: int.parse(data['port'] ?? '22'),
      user: data['user'],
      rememberPassword: remember,
      credentialId: id,
      connectOnStartup: id != null && data['connectOnStartup'] == true,
    );
  }

  String _encode() => jsonEncode({
    'name': name,
    'host': host,
    'port': '$port',
    'user': user,
    if (!rememberPassword) 'rememberPassword': false,
    if (hasPassword) 'credentialId': _credentialId,
    if (connectOnStartup) 'connectOnStartup': true,
  });

  static List<SshProfile> _load(SharedPreferences prefs) =>
      (prefs.getStringList(_storage) ?? []).map(SshProfile._decode).toList();

  SshProfile _withoutStartup() => SshProfile(
    name: name,
    host: host,
    port: port,
    user: user,
    rememberPassword: rememberPassword,
    credentialId: _credentialId,
  );

  static String _newId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(16, (_) => random.nextInt(256)));
  }

  /// Rotate the reference when replacing a password so a failed preferences
  /// write cannot replace the password used by the previous profile.
  static Future<void> _persist(
    SharedPreferences prefs,
    List<SshProfile> next, {
    required SshProfile? previous,
    required SshProfile? updated,
    required String password,
  }) async {
    final oldKey = previous?._passwordKey;
    final newKey = updated?._passwordKey;
    final writing = newKey != null && newKey != oldKey;
    if (writing) await _secureStorage.write(key: newKey, value: password);
    final original = prefs.getStringList(_storage) ?? [];
    try {
      if (!await prefs.setStringList(
        _storage,
        next.map((p) => p._encode()).toList(),
      )) {
        throw StateError('SSH profile save failed');
      }
      if (oldKey != null && oldKey != newKey) {
        await _secureStorage.delete(key: oldKey);
      }
    } catch (_) {
      try {
        await prefs.setStringList(_storage, original);
      } finally {
        if (writing) await _secureStorage.delete(key: newKey);
      }
      rethrow;
    }
  }
}
