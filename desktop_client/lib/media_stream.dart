import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

const mediaTypes = {
  'mp4': 'video/mp4',
  'mov': 'video/quicktime',
  'm4v': 'video/x-m4v',
  'mkv': 'video/x-matroska',
  'mp3': 'audio/mpeg',
  'wav': 'audio/wav',
  'flac': 'audio/flac',
  'aac': 'audio/aac',
  'ogg': 'audio/ogg',
  'm4a': 'audio/mp4',
  'aiff': 'audio/aiff',
};

final audioExtensions = {
  for (final type in mediaTypes.entries)
    if (type.value.startsWith('audio/')) type.key,
};

/// AVPlayer can't open Matroska itself, even to determine its duration.
typedef HlsSource = ({int durationMs, int shortSide});

/// Serve AVPlayer's overlapping byte ranges directly from the incoming
/// download. Keep only four blocks (16 MiB with the current transfer API).
class MediaStreamServer {
  MediaStreamServer._(
    this._server,
    this.url,
    this._total,
    this._blockSize,
    this._read,
    this._video,
    this.hlsSource,
  );

  final HttpServer _server;
  final Uri url;
  final int _total, _blockSize;
  final Stream<List<int>> Function(int) _read;
  final _VideoSegments? _video;
  final HlsSource? hlsSource;
  bool get canTranscode => _video != null;
  final _blocks = <_MediaBlock>[];
  final _sockets = <Socket>{};
  static const _capacity = 4;
  bool _closed = false;

  static Future<MediaStreamServer> open(
    String ext,
    int total,
    int blockSize,
    Stream<List<int>> Function(int) read, {
    Stream<List<int>>? initial,
    Future<Uint8List> Function(int height, int index)? segment,
    HlsSource? hlsSource,
  }) async {
    if (total <= 0) throw const FormatException('媒体文件为空');
    final random = Random.secure();
    final key = base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = Uri.http('127.0.0.1:${server.port}', '/$key.$ext');
    final proxy = MediaStreamServer._(
      server,
      url,
      total,
      blockSize,
      read,
      segment == null ? null : _VideoSegments(segment),
      hlsSource,
    );
    if (initial != null) proxy._start(0, initial);
    server.listen((req) => proxy._serve(req, mediaTypes[ext]!));
    return proxy;
  }

  Future<void> close() async {
    _closed = true;
    _video?.clear();
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
    for (final block in _blocks) {
      block.cancel();
    }
    _blocks.clear();
    await _server.close(force: true);
  }

  _MediaBlock _start(int offset, Stream<List<int>> source) {
    if (_blocks.length >= _capacity) {
      final oldest = _blocks.firstWhere(
        (b) => b.users == 0,
        orElse: () => _blocks.first,
      );
      _blocks.remove(oldest);
      oldest.cancel();
    }
    final block = _MediaBlock(offset, min(_total - offset, _blockSize));
    _blocks.add(block);
    block.listen(source, () => _blocks.remove(block));
    return block;
  }

  _MediaBlock _get(int start) {
    // A seek far beyond the downloaded prefix should not wait for the gap.
    for (final block in _blocks.reversed) {
      if (start >= block.offset &&
          start < block.end &&
          start <= block.available + 128 * 1024) {
        _blocks.remove(block);
        _blocks.add(block);
        return block;
      }
    }
    return _start(start, _read(start));
  }

  Future<void> _serve(HttpRequest req, String type) async {
    final res = req.response;
    Socket? socket;
    try {
      if (!_closed &&
          _video != null &&
          req.uri.path.startsWith('${url.path}/')) {
        await _video.serve(req);
        return;
      }
      if (_closed || hlsSource != null || req.uri.path != url.path) {
        res.statusCode = 404;
        return;
      }
      if (req.method != 'GET' && req.method != 'HEAD') {
        res.statusCode = 405;
        return;
      }
      res.headers.set('Accept-Ranges', 'bytes');
      res.headers.set('Cache-Control', 'no-store');
      res.headers.set('Content-Type', type);
      var start = 0, end = _total - 1;
      final range = req.headers['range']?.join(',');
      if (range != null) {
        final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
        final left = int.tryParse(match?[1] ?? '');
        final right = int.tryParse(match?[2] ?? '');
        start = left ?? max(0, _total - (right ?? 0));
        if (left != null && right != null) end = min(end, right);
        if (start > end ||
            (left == null && match?[1] != '') ||
            (right == null && match?[2] != '')) {
          res.statusCode = 416;
          res.headers.set('Content-Range', 'bytes */$_total');
          return;
        }
        res.statusCode = 206;
        res.headers.set('Content-Range', 'bytes $start-$end/$_total');
      }
      res.contentLength = end - start + 1;
      res.bufferOutput = false;
      if (req.method == 'HEAD') return;
      var aborted = false;
      _MediaBlock? active;
      void disconnect() {
        aborted = true;
        active?._notify();
      }

      final longRange = res.contentLength > _blockSize;
      IOSink sink = res;
      while (start <= end && !_closed && !aborted) {
        final block = _get(start);
        active = block;
        block.users++;
        final limit = min(end + 1, block.end);
        _MediaBlock? ahead;
        try {
          while (start < limit && !_closed && !aborted) {
            if (start >= block.available) {
              await block.waitForData();
              continue;
            }
            // HttpResponse.done may not fire on a mid-response disconnect.
            // Observe the loopback socket for long ranges so a seek stops
            // the old read instead of downloading the rest of the movie.
            if (longRange && socket == null) {
              res.persistentConnection = false;
              final client = await res.detachSocket();
              socket = client;
              if (_closed) return;
              _sockets.add(client);
              client.listen(
                null,
                onDone: disconnect,
                onError: (Object _) => disconnect(),
              );
              client.done.ignore();
              sink = client;
            }
            final next = min(limit, block.available);
            sink.add(
              Uint8List.sublistView(
                block.bytes,
                start - block.offset,
                next - block.offset,
              ),
            );
            start = next;
            // Hide the next round trip only for requests crossing this block.
            if (ahead == null &&
                end >= block.end &&
                block.end - start <= _blockSize ~/ 4 &&
                (_blocks.length < _capacity ||
                    _blocks.any((b) => b.users == 0))) {
              ahead = _get(block.end);
            }
            await sink.flush();
          }
        } finally {
          active = null;
          block.users--;
          if (aborted || start < limit) {
            for (final pending in [block, ?ahead]) {
              if (pending.users == 0 && pending.available < pending.end) {
                _blocks.remove(pending);
                pending.cancel();
              }
            }
          }
        }
      }
    } catch (_) {
      // A disconnected local range must not invalidate other readers' data.
      if (socket == null) {
        try {
          res.statusCode = 502;
          res.headers.removeAll('Content-Range');
          res.contentLength = 0;
        } catch (_) {}
      }
    } finally {
      if (socket != null) {
        _sockets.remove(socket);
        socket.destroy();
      } else {
        try {
          await res.close();
        } catch (_) {}
      }
    }
  }
}

/// One append-only download shared by all requests covering this offset.
class _MediaBlock {
  _MediaBlock(this.offset, int length)
    : bytes = Uint8List(length),
      available = offset;
  final int offset;
  final Uint8List bytes;
  int get end => offset + bytes.length;
  int available;
  int users = 0;
  StreamSubscription<List<int>>? _subscription;
  Completer<void>? _progress;
  bool _failed = false;

  void listen(Stream<List<int>> source, void Function() remove) {
    void fail() {
      remove();
      cancel();
    }

    _subscription = source.listen(
      (chunk) {
        if (chunk.length > end - available) {
          fail();
          return;
        }
        bytes.setRange(
          available - offset,
          available - offset + chunk.length,
          chunk,
        );
        available += chunk.length;
        _notify();
      },
      onError: (Object _) => fail(),
      onDone: () {
        _subscription = null;
        if (available != end) fail();
      },
    );
  }

  void _notify() {
    _progress?.complete();
    _progress = null;
  }

  Future<void> waitForData() {
    if (_failed) throw const FormatException('媒体分块不完整');
    return (_progress ??= Completer<void>()).future;
  }

  void cancel() {
    _failed = true;
    _notify();
    unawaited(_subscription?.cancel());
    _subscription = null;
  }
}

/// Local VOD playlists keep file paths and transfer tokens out of AVPlayer.
/// The remote transcoder produces an independently seekable TS every 4s.
class _VideoSegments {
  _VideoSegments(this.fetch);

  final Future<Uint8List> Function(int height, int index) fetch;
  static const _step = 4000;
  static const _heights = {240, 360, 480, 720, 1080, 1440};
  final _recent = <(int, int), Future<Uint8List>>{};

  void clear() => _recent.clear();

  Future<Uint8List> _load(int height, int index) async {
    final key = (height, index);
    final hit = _recent[key];
    if (hit != null) return hit;
    // AVPlayer may ask for the same three segments again after the exact seek.
    if (_recent.length >= 4) _recent.remove(_recent.keys.first);
    final pending = fetch(height, index).timeout(const Duration(seconds: 35));
    _recent[key] = pending;
    try {
      final bytes = await pending;
      if (bytes.isEmpty) throw const FormatException('视频分段为空');
      return bytes;
    } catch (_) {
      if (_recent[key] == pending) _recent.remove(key);
      rethrow;
    }
  }

  Future<void> serve(HttpRequest req) async {
    final res = req.response;
    if (req.method != 'GET' && req.method != 'HEAD') {
      res.statusCode = 405;
      return;
    }
    final parts = req.uri.pathSegments;
    if (parts.length != 4) {
      res.statusCode = 404;
      return;
    }
    final height = int.tryParse(parts[1]);
    final duration = int.tryParse(parts[2]);
    if (height == null ||
        !_heights.contains(height) ||
        duration == null ||
        duration < 1 ||
        duration > _step * 151200) {
      res.statusCode = 404;
      return;
    }
    res.headers.set('Cache-Control', 'no-store');
    final count = (duration + _step - 1) ~/ _step;
    if (parts.last == 'index.m3u8') {
      final playlist = StringBuffer()
        ..writeln('#EXTM3U')
        ..writeln('#EXT-X-VERSION:3')
        ..writeln('#EXT-X-TARGETDURATION:4')
        ..writeln('#EXT-X-MEDIA-SEQUENCE:0')
        ..writeln('#EXT-X-PLAYLIST-TYPE:VOD');
      final start = int.tryParse(req.uri.queryParameters['start'] ?? '');
      if (start != null && start > 0 && start < duration) {
        playlist.writeln(
          '#EXT-X-START:TIME-OFFSET=${(start / 1000).toStringAsFixed(3)},PRECISE=YES',
        );
      }
      for (var i = 0; i < count; i++) {
        final length = min(_step, duration - i * _step) / 1000;
        playlist.writeln('#EXTINF:${length.toStringAsFixed(3)},');
        playlist.writeln('$i.ts');
      }
      playlist.writeln('#EXT-X-ENDLIST');
      res.headers.set('Content-Type', 'application/vnd.apple.mpegurl');
      final bytes = utf8.encode(playlist.toString());
      res.contentLength = bytes.length;
      if (req.method == 'GET') res.add(bytes);
      return;
    }
    final match = RegExp(r'^(\d+)\.ts$').firstMatch(parts.last);
    final index = int.tryParse(match?[1] ?? '');
    if (index == null || index >= count) {
      res.statusCode = 404;
      return;
    }
    final bytes = await _load(height, index);
    res.headers.set('Content-Type', 'video/mp2t');
    res.contentLength = bytes.length;
    if (req.method == 'GET') res.add(bytes);
  }
}
