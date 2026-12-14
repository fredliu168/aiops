import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// A private loopback range endpoint; credentials never reach the media engine.
class VideoStreamSource {
  VideoStreamSource(this.total, this.read);
  final int total;
  final Future<Uint8List> Function(int offset) read;
  HttpServer? _server;
  bool _closed = false;

  Future<Uri> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    final token = List.generate(
      32,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    server.listen((request) async {
      final response = request.response;
      try {
        if (request.uri.path != '/$token' ||
            !['GET', 'HEAD'].contains(request.method)) {
          response.statusCode = 404;
          return;
        }
        var start = 0, end = total - 1;
        final range = request.headers.value('range');
        if (range != null) {
          final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
          if (match == null || (match[1]!.isEmpty && match[2]!.isEmpty)) {
            response.statusCode = 416;
            return;
          }
          if (match[1]!.isEmpty) {
            start = max(0, total - int.parse(match[2]!));
          } else {
            start = int.parse(match[1]!);
            if (match[2]!.isNotEmpty) end = min(end, int.parse(match[2]!));
          }
          if (start > end || start >= total) {
            response.statusCode = 416;
            response.headers.set('content-range', 'bytes */$total');
            return;
          }
          response.statusCode = 206;
          response.headers.set('content-range', 'bytes $start-$end/$total');
        }
        response.headers.set('accept-ranges', 'bytes');
        response.headers.set('cache-control', 'no-store');
        response.headers.contentType = ContentType.binary;
        response.contentLength = max(0, end - start + 1);
        if (request.method == 'HEAD') return;
        for (var offset = start; offset <= end && !_closed;) {
          final bytes = await read(offset);
          if (_closed) return;
          if (bytes.isEmpty) throw const FormatException('视频分块为空');
          final count = min(bytes.length, end - offset + 1);
          response.add(Uint8List.sublistView(bytes, 0, count));
          await response.flush();
          offset += count;
        }
      } catch (_) {
        // Includes a disconnected player while seeking or closing its window.
      } finally {
        await response.close().catchError((Object _) {});
      }
    });
    return Uri.parse('http://127.0.0.1:${server.port}/$token');
  }

  Future<void> close() async {
    _closed = true;
    await _server?.close(force: true);
  }
}
