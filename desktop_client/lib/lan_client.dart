import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

enum LanCommand { status, resume, pause, automatic, relayOnly }

class LanStatus {
  LanStatus._(Map<String, dynamic> data)
    : local = data['local'] as String,
      peer = data['peer'] as String,
      path = data['path'] as String,
      sameLan = data['same_lan'] == true,
      relayOnly = data['relay_only'] as bool,
      rtt = data['rtt_ms'] as int?,
      sent = data['sent'] as int,
      received = data['received'] as int {
    for (final host in [local, peer]) {
      if (InternetAddress.tryParse(host)?.type != InternetAddressType.IPv4) {
        throw const FormatException();
      }
    }
  }

  final String local, peer, path;
  final int? rtt;
  final int sent, received;
  final bool relayOnly, sameLan;
  bool get online => path == 'direct' || path == 'relay';
}

/// The local agent only accepts a one-use challenge response. Never send the
/// panel key or the privileged server credential to the loopback listener.
class LanClient {
  static bool validKey(String input) =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(input);

  static Future<LanStatus> call(
    String secret,
    LanCommand command, {
    int port = 27967,
  }) async {
    if (!validKey(secret)) throw const FormatException();
    final key = [
      for (var i = 0; i < 64; i += 2)
        int.parse(secret.substring(i, i + 2), radix: 16),
    ];
    const limit = Duration(seconds: 3);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: limit,
    );
    Future<LanStatus> exchange() async {
      final bytes = <int>[];
      await for (final part in socket) {
        final before = bytes.length;
        bytes.addAll(part);
        if (bytes.length > 4096) throw const FormatException();
        if (before < 32 && bytes.length >= 32) {
          if (bytes.length != 32) throw const FormatException();
          final mac = Hmac(sha256, key).convert([
            ...ascii.encode('XLAN/1 request'),
            ...bytes,
            command.index,
          ]);
          socket.add([command.index, ...mac.bytes]);
          await socket.flush();
        }
      }
      if (bytes.length <= 64) throw const FormatException();
      final body = bytes.sublist(64);
      final mac = Hmac(sha256, key).convert([
        ...ascii.encode('XLAN/1 response'),
        ...bytes.take(32),
        command.index,
        ...body,
      ]);
      var diff = 0;
      for (var i = 0; i < 32; i++) {
        diff |= bytes[32 + i] ^ mac.bytes[i];
      }
      if (diff != 0) throw const FormatException();
      return LanStatus._(jsonDecode(utf8.decode(body)) as Map<String, dynamic>);
    }

    try {
      return await exchange().timeout(limit);
    } finally {
      socket.destroy();
    }
  }
}
