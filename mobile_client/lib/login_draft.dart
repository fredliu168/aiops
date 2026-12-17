import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

typedef LoginDraft = ({String address, String secret});

/// Only used while the app is away. A cold start consumes the snapshot once.
class LoginDraftStore {
  const LoginDraftStore([
    this.storage = const FlutterSecureStorage(
      iOptions: IOSOptions(
        accessibility: KeychainAccessibility.unlocked_this_device,
      ),
    ),
  ]);

  final FlutterSecureStorage storage;
  static const _key = 'xingxun.login.draft.v1';
  static const lifetime = Duration(minutes: 30);

  Future<void> save(LoginDraft draft) {
    if (draft.address.isEmpty && draft.secret.isEmpty) return clear();
    return storage.write(
      key: _key,
      value: jsonEncode({
        'address': draft.address,
        'secret': draft.secret,
        'savedAt': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  Future<void> clear() => storage.delete(key: _key);

  Future<LoginDraft?> take() async {
    final value = await storage.read(key: _key);
    if (value == null) return null;
    await clear();
    try {
      if (jsonDecode(value) case {
        'address': String address,
        'secret': String secret,
        'savedAt': int savedAt,
      }) {
        final age = DateTime.now().millisecondsSinceEpoch - savedAt;
        if (age >= 0 && age < lifetime.inMilliseconds) {
          return (address: address, secret: secret);
        }
      }
    } on FormatException {
      // Treat an unreadable snapshot as empty. Never log login data.
    }
    return null;
  }
}
