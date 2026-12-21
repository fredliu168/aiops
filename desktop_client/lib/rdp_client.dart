import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'desktop_transport.dart';

@Native<
  Pointer<Void> Function(Uint16, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
>(symbol: 'xx_rdp_open')
external Pointer<Void> _open(
  int port,
  Pointer<Utf8> host,
  Pointer<Utf8> user,
  Pointer<Utf8> password,
);

@Native<
  Int32 Function(
    Pointer<Void>,
    Pointer<Pointer<Uint8>>,
    Pointer<Uint16>,
    Pointer<Uint16>,
  )
>(symbol: 'xx_rdp_poll')
external int _poll(
  Pointer<Void> session,
  Pointer<Pointer<Uint8>> data,
  Pointer<Uint16> width,
  Pointer<Uint16> height,
);

@Native<Void Function(Pointer<Void>, Uint16, Uint16, Uint16, Uint16)>(
  symbol: 'xx_rdp_input',
)
external void _input(Pointer<Void> session, int kind, int code, int x, int y);

@Native<Void Function(Pointer<Void>)>(symbol: 'xx_rdp_close')
external void _close(Pointer<Void> session);

class RdpClient implements DesktopTransport {
  RdpClient(int port, String host, String user, String password) {
    if ([host, user, password].any((s) => s.contains('\x00'))) {
      throw const FormatException('Invalid RDP parameter');
    }
    _session = using((arena) {
      final secret = password.toNativeUtf8(allocator: arena);
      try {
        return _open(
          port,
          host.toNativeUtf8(allocator: arena),
          user.toNativeUtf8(allocator: arena),
          secret,
        );
      } finally {
        secret
            .cast<Uint8>()
            .asTypedList(secret.length)
            .fillRange(0, secret.length, 0);
      }
    });
    if (_session == nullptr) {
      throw StateError('Invalid RDP configuration / 请检查 RDP 参数');
    }
  }
  late Pointer<Void> _session;

  Future<void> run(
    Future<void> Function(Uint8List, int, int) render,
    Future<bool> Function(String) verify,
  ) async {
    final data = calloc<Pointer<Uint8>>();
    final width = calloc<Uint16>();
    final height = calloc<Uint16>();
    try {
      while (_session != nullptr) {
        final status = _poll(_session, data, width, height);
        if (status == 1) {
          final pixels = Uint8List.fromList(
            data.value.asTypedList(width.value * height.value * 4),
          );
          await render(pixels, width.value, height.value);
        } else if (status == 2) {
          final hash = data.value
              .asTypedList(32)
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join(':')
              .toUpperCase();
          final accepted = await verify(hash);
          if (_session != nullptr) _input(_session, 4, accepted ? 1 : 0, 0, 0);
          if (!accepted) throw StateError('RDP certificate rejected / 已拒绝证书');
        } else if (status < 0) {
          throw StateError(
            status == -2
                ? 'RDP disconnected / RDP 已断开'
                : 'RDP connection failed / 请检查 RDP 服务、证书和账号密码',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 16));
      }
    } finally {
      calloc.free(data);
      calloc.free(width);
      calloc.free(height);
    }
  }

  @override
  void pointer(int mask, int x, int y) {
    if (_session != nullptr) _input(_session, 0, mask, x, y);
  }

  @override
  void key(int code, bool down) {
    if (_session != nullptr) _input(_session, down ? 1 : 2, code, 0, 0);
  }

  @override
  void close() {
    if (_session == nullptr) return;
    _close(_session);
    _session = nullptr;
  }
}
