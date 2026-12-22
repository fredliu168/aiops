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
    this._credentialId,
    this._profileId,
    this._playgroundRef,
  });

  static const _storage = 'ssh.profiles.v1';
  final String name, host, user;
  final int port;
  final bool rememberPassword;
  final String? _credentialId, _profileId, _playgroundRef;

  // Unlike MCP grants, a saved connection's chats survive password rotation.
  String? get _chatRef => _playgroundRef ?? _profileId ?? _credentialId;
  String get _playgroundId {
    final identity = jsonEncode([_chatRef, host, port, user]);
    return sha256.convert(utf8.encode(identity)).toString();
  }

  // Never grant access by list position or alias. Changing the login, endpoint
  // or saved credential invalidates any previous MCP authorization.
  String get _mcpId {
    final identity = jsonEncode([_credentialId, _profileId, host, port, user]);
    return sha256.convert(utf8.encode(identity)).toString().substring(0, 24);
  }

  ServerProfile get _server {
    final origin = Uri(
      scheme: 'ssh',
      userInfo: user,
      host: host,
      port: port,
    ).toString();
    return ServerProfile(
      id: origin,
      origin: origin,
      name: name.isEmpty ? address : name,
    );
  }

  bool get hasPassword => _credentialId != null;
  String get address {
    final displayHost = host.contains(':') && !host.startsWith('[')
        ? '[$host]'
        : host;
    return '$user@$displayHost:$port';
  }

  String get label => '$name  $address'.trim();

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

  factory SshProfile._decode(String record, int index) {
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
      playgroundRef: data['playgroundRef'],
      // Older passwordless entries have no unique identifier. Give each
      // a distinct reference, persisted on the next edit of the SSH list.
      profileId: data['profileId'] ?? (id == null ? 'legacy-$index' : null),
    );
  }

  String _encode() => jsonEncode({
    'name': name,
    'host': host,
    'port': '$port',
    'user': user,
    if (!rememberPassword) 'rememberPassword': false,
    if (hasPassword) 'credentialId': _credentialId,
    if (_profileId != null) 'profileId': _profileId,
    if (_playgroundRef != null && _playgroundRef != _profileId)
      'playgroundRef': _playgroundRef,
  });

  static List<SshProfile> _load(SharedPreferences prefs) => [
    for (final (index, record)
        in (prefs.getStringList(_storage) ?? <String>[]).indexed)
      SshProfile._decode(record, index),
  ];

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
