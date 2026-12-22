import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

enum LanCommand { status, resume, pause, automatic, relayOnly }

/// Only locate tools from the unpacked desktop distribution. The user
/// chooses which script, if any, to run in Explorer.
class WindowsLanTools {
  static Future<Directory?> locate(File executable) async {
    final folder = Directory.fromUri(executable.parent.uri.resolve('lan'));
    if (await FileSystemEntity.type(folder.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    for (final name in const [
      'xingxun-lan.exe',
      'wintun.dll',
      'WINTUN-LICENSE.txt',
      'SHA256SUMS',
      'Manage.ps1',
      'Install.cmd',
      'PanelKey.cmd',
      'Start.cmd',
      'Stop.cmd',
      'Uninstall.cmd',
    ]) {
      final file = File.fromUri(folder.uri.resolve(name));
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() == 0) {
        return null;
      }
    }
    return folder;
  }

  static Future<bool> openFolder() async {
    if (!Platform.isWindows) return false;
    final folder = await locate(File(Platform.resolvedExecutable));
    if (folder == null) return false;
    final root = Platform.environment['SystemRoot'];
    if (root == null || !Directory(root).isAbsolute) {
      throw const FileSystemException('Windows directory unavailable');
    }
    await Process.start('$root\\explorer.exe', [
      folder.path,
    ], mode: ProcessStartMode.detached);
    return true;
  }
}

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
