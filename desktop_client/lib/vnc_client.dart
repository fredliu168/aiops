import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_des/dart_des.dart';

import 'desktop_transport.dart';

/// RFB 3.3, 3.7 and 3.8 over the local endpoint of an HTTPS tunnel.
class VncClient implements DesktopTransport {
  VncClient(this.socket) : _input = StreamIterator(socket);
  final Socket socket;
  final StreamIterator<Uint8List> _input;
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;
  bool _closed = false;
  int width = 0, height = 0;
  late Uint8List pixels;

  Future<Uint8List> _read(int length) async {
    final data = Uint8List(length);
    for (int pos = 0; pos < length;) {
      if (_offset == _chunk.length) {
        if (!await _input.moveNext()) {
          throw const SocketException('VNC disconnected');
        }
        _chunk = _input.current;
        _offset = 0;
      }
      final count = (_chunk.length - _offset).clamp(0, length - pos);
      data.setRange(pos, pos + count, _chunk, _offset);
      _offset += count;
      pos += count;
    }
    return data;
  }

  Future<int> _byte() async => (await _read(1)).first;
  Future<int> _uint() async =>
      ByteData.sublistView(await _read(4)).getUint32(0);
  Future<void> _skipText() async {
    final size = await _uint();
    if (size > 1048576) throw const FormatException('VNC message too large');
    await _read(size);
  }

  Future<void> initialize(String password) async {
    final version = ascii.decode(await _read(12));
    if (!RegExp(r'^RFB 003\.\d{3}\n$').hasMatch(version)) {
      throw const FormatException('Invalid VNC greeting');
    }
    final minor = int.parse(version.substring(8, 11));
    if (minor < 3) throw const FormatException('Unsupported VNC version');
    final v = minor >= 8
        ? 8
        : minor >= 7
        ? 7
        : 3;
    socket.add(ascii.encode('RFB 003.00$v\n'));
    final auth = password.isEmpty ? 1 : 2;
    final methods = v == 3 ? [await _uint()] : await _read(await _byte());
    if (!methods.contains(auth)) {
      throw FormatException(
        password.isEmpty && methods.contains(2)
            ? 'VNC password required / 请输入 VNC 密码'
            : 'Unsupported VNC authentication / 请检查 VNC 认证方式',
      );
    }
    if (v != 3) socket.add([auth]);
    if (auth == 2) {
      final key = Uint8List(8);
      if (password.codeUnits.any((unit) => unit > 255)) {
        throw const FormatException(
          'VNC password must be Latin-1 / VNC 密码仅支持 Latin-1 字符',
        );
      }
      final bytes = latin1.encode(password);
      for (var i = 0; i < bytes.length && i < 8; i++) {
        for (var bit = 0; bit < 8; bit++) {
          key[i] |= ((bytes[i] >> bit) & 1) << (7 - bit);
        }
      }
      final des = DES(
        key: key,
        mode: DESMode.ECB,
        paddingType: DESPaddingType.None,
      );
      socket.add(des.encrypt(await _read(16)));
    }
    if (auth == 2 || v == 8) {
      final result = await _uint();
      if (result == 2) {
        throw const FormatException(
          'Too many VNC attempts. Try later. / VNC 尝试次数过多，请稍后再试。',
        );
      }
      if (result != 0) {
        if (auth == 2 && minor == 889) {
          throw const FormatException(
            'Use the VNC password set in Mac Sharing. / Mac 拒绝了 VNC 认证。请核对「系统设置 → 通用 → 共享」中屏幕共享或远程管理的 VNC 专用密码。',
          );
        }
        throw const FormatException(
          'VNC authentication failed / VNC 认证失败，请核对 VNC 密码和认证方式。',
        );
      }
    }
    socket.add([1]); // Shared desktop
    final header = ByteData.sublistView(await _read(20));
    await _skipText();
    _resize(header.getUint16(0), header.getUint16(2));
    // Little-endian 32-bit true colour, RGBX. Raw and DesktopSize.
    socket.add([
      0,
      0,
      0,
      0,
      32,
      24,
      0,
      1,
      0,
      255,
      0,
      255,
      0,
      255,
      0,
      8,
      16,
      0,
      0,
      0,
      2,
      0,
      0,
      2,
      0,
      0,
      0,
      0,
      255,
      255,
      255,
      33,
    ]);
  }

  void _resize(int w, int h) {
    if (w == 0 || h == 0 || w * h > 16777216) {
      throw const FormatException('Invalid VNC desktop size');
    }
    width = w;
    height = h;
    pixels = Uint8List(w * h * 4);
  }

  Future<void> run(Future<void> Function() render) async {
    var incremental = false;
    while (!_closed) {
      socket.add([
        3,
        incremental ? 1 : 0,
        0,
        0,
        0,
        0,
        width >> 8,
        width & 255,
        height >> 8,
        height & 255,
      ]);
      while (true) {
        final type = await _byte();
        if (type == 0) break;
        if (type == 2) continue; // Bell
        if (type != 3) throw const FormatException('Unknown VNC message');
        await _read(3);
        await _skipText(); // Ignore server clipboard.
      }
      incremental = true;
      final count = ByteData.sublistView(await _read(3)).getUint16(1);
      for (var i = 0; i < count; i++) {
        final r = ByteData.sublistView(await _read(12));
        final x = r.getUint16(0),
            y = r.getUint16(2),
            w = r.getUint16(4),
            h = r.getUint16(6);
        final encoding = r.getInt32(8);
        if (encoding == -223) {
          _resize(w, h);
          incremental = false;
          continue;
        }
        if (encoding != 0 || x + w > width || y + h > height || w * h == 0) {
          throw const FormatException('Invalid VNC rectangle');
        }
        final data = await _read(w * h * 4);
        for (int a = 3; a < data.length; a += 4) {
          data[a] = 255;
        }
        for (int row = 0; row < h; row++) {
          final start = ((y + row) * width + x) * 4;
          pixels.setRange(start, start + w * 4, data, row * w * 4);
        }
      }
      if (incremental && count > 0 && !_closed) await render();
    }
  }

  @override
  void pointer(int mask, int x, int y) {
    if (!_closed) socket.add([5, mask, x >> 8, x & 255, y >> 8, y & 255]);
  }

  @override
  void key(int sym, bool down) {
    if (!_closed) {
      socket.add(
        (ByteData(8)
              ..setUint8(0, 4)
              ..setUint8(1, down ? 1 : 0)
              ..setUint32(4, sym))
            .buffer
            .asUint8List(),
      );
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    socket.destroy();
    unawaited(_input.cancel());
  }
}
