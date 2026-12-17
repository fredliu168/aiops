import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'api.dart';

class ServerProfile {
  factory ServerProfile({
    required String name,
    required String address,
    required String secret,
  }) {
    final target = serverUri(address);
    final key = secret.trim();
    validateServerSecret(key);
    return ServerProfile._(name.trim(), target.toString(), key);
  }

  const ServerProfile._(this.name, this.address, this.secret);

  final String name, address, secret;

  String get label {
    if (name.isNotEmpty) return name;
    final uri = Uri.parse(address);
    return '${uri.authority}${uri.path}';
  }
}

class ServerProfileStore {
  const ServerProfileStore([
    this.storage = const FlutterSecureStorage(
      iOptions: IOSOptions(
        accountName: 'xingxun.servers',
        accessibility: KeychainAccessibility.unlocked_this_device,
      ),
    ),
  ]);

  final FlutterSecureStorage storage;
  static const _prefix = 'xingxun.server.v1.';

  // Keychain account names are metadata. Keep the URL inside the value.
  Future<String> _key(String address) async {
    final digest = await Sha256().hash(utf8.encode(address));
    return '$_prefix${base64Url.encode(digest.bytes)}';
  }

  Future<void> save(ServerProfile profile) async {
    await storage.write(
      key: await _key(profile.address),
      value: jsonEncode({
        'name': profile.name,
        'address': profile.address,
        'secret': profile.secret,
      }),
    );
  }

  Future<void> remove(String address) async {
    await storage.delete(key: await _key(serverUri(address).toString()));
  }

  Future<List<ServerProfile>> load() async {
    final profiles = <ServerProfile>[];
    final entries = await storage.readAll();
    for (final entry in entries.entries) {
      if (!entry.key.startsWith(_prefix)) continue;
      try {
        if (jsonDecode(entry.value) case {
          'name': String name,
          'address': String address,
          'secret': String secret,
        }) {
          final profile = ServerProfile(
            name: name,
            address: address,
            secret: secret,
          );
          if (entry.key == await _key(profile.address)) profiles.add(profile);
        }
      } on FormatException {
        // Ignore only the damaged record. Never log credentials.
      }
    }
    profiles.sort((a, b) {
      final byLabel = a.label.compareTo(b.label);
      return byLabel != 0 ? byLabel : a.address.compareTo(b.address);
    });
    return profiles;
  }
}
