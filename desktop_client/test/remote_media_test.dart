import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';
import 'package:xingxun_desktop/media_stream.dart';

class _MediaApi extends ServerApi {
  _MediaApi(int port, {this.path = 'sample.mp4', this.homePreview = false})
    : super(
        ServerProfile(
          id: 'demo',
          name: 'test',
          origin: 'http://127.0.0.1:$port',
        ),
        '00' * 32,
      );

  final String path;
  final bool homePreview;
  int authorizations = 0;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    expect(op, {
      'op': 'transfer',
      'file': homePreview
          ? {'direction': 'homestream', 'path': path}
          : {'direction': 'download', 'path': path, 'stream': true},
    });
    return {'token': 'media-${++authorizations}'};
  }
}

void main() {
  test('超大 MKV 只探测时长和分辨率，按需读取 HLS 分片', () async {
    expect(mediaTypes['mkv'], 'video/x-matroska');
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = _MediaApi(upstream.port, path: 'video.MKV');
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final requests = <String>[];
    addTearDown(() async {
      client.close(force: true);
      api.close();
      await upstream.close(force: true);
    });
    upstream.listen((req) async {
      await req.drain<void>();
      expect(req.headers.value('authorization'), 'Bearer media-1');
      expect(req.headers.value('x-offset'), '0');
      final res = req.response;
      res.headers.set('x-total', 14376529431);
      res.headers.set('x-version', 'v1');
      if (req.headers.value('x-probe') == '1') {
        requests.add('probe');
        res.headers.set('x-video-hls', '1');
        res.headers.set('x-video-duration-ms', 7639298);
        res.headers.set('x-video-width', 3840);
        res.headers.set('x-video-height', 1608);
      } else {
        expect(req.headers.value('x-video-height'), '480');
        requests.add(req.headers.value('x-video-segment')!);
        res.headers.set('Content-Type', 'video/mp2t');
        res.add([0x47, 1]);
      }
      await res.close();
    });
    final proxy = await openRemoteMedia(api, api.path, 'mkv');
    addTearDown(proxy.close);
    expect(proxy.hlsSource, (durationMs: 7639298, shortSide: 1608));
    expect(proxy.canTranscode, isTrue);
    final original = await (await client.getUrl(proxy.url)).close();
    expect(original.statusCode, 404);
    await original.drain<void>();
    final base = '${proxy.url}/480/7639298';
    final playlist = await (await client.getUrl(Uri.parse('$base/index.m3u8')))
        .close();
    expect(
      await utf8.decoder.bind(playlist).join(),
      contains('#EXTINF:3.298,\n1909.ts\n#EXT-X-ENDLIST'),
    );
    for (final index in [0, 955]) {
      final res = await (await client.getUrl(Uri.parse('$base/$index.ts')))
          .close();
      expect(res.statusCode, 200);
      expect(await res.expand((e) => e).toList(), [0x47, 1]);
    }
    expect(requests, ['probe', '0', '955']);
  });

  test('MKV 无可用转码信息时提示原因，不尝试下载原文件', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = _MediaApi(upstream.port, path: 'sample.mkv');
    addTearDown(() async {
      api.close();
      await upstream.close(force: true);
    });
    upstream.listen((req) async {
      await req.drain<void>();
      expect(req.headers.value('x-probe'), '1');
      req.response.headers.set('x-total', 1000);
      req.response.headers.set('x-version', 'v1');
      await req.response.close();
    });
    await expectLater(
      openRemoteMedia(api, api.path, 'mkv'),
      throwsA(
        isA<HttpException>().having(
          (e) => e.message,
          'message',
          contains('MKV'),
        ),
      ),
    );
  });

  for (final home in [true, false]) {
    test(
      '${home ? '主目录' : '工作区'} 13170 MiB 的影片可从片头跳到片尾再返回，不截断偏移或下载中间内容',
      () async {
        const total = 13170 * 1024 * 1024;
        const tail = total - 4;
        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final api = _MediaApi(upstream.port, homePreview: home);
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        final offsets = <int>[];
        addTearDown(() async {
          client.close(force: true);
          api.close();
          await upstream.close(force: true);
        });
        upstream.listen((req) async {
          await req.drain<void>();
          final offset = int.parse(req.headers.value('x-offset')!);
          offsets.add(offset);
          final res = req.response;
          res.headers.set('x-total', total);
          res.headers.set('x-version', 'original');
          if (offset == 0) {
            res.add(Uint8List(4 * 1024 * 1024)..setAll(0, [1, 2, 3, 4]));
          } else if (offset == tail) {
            res.add([5, 6, 7, 8]);
          } else {
            res.statusCode = 416;
          }
          await res.close();
        });

        final proxy = await openRemoteMedia(
          api,
          'sample.mp4',
          'mp4',
          homePreview: home,
        );
        addTearDown(proxy.close);
        final head = await (await client.headUrl(proxy.url)).close();
        expect(head.contentLength, total);
        await head.drain<void>();

        Future<void> check(String range, int start, List<int> expected) async {
          final req = await client.getUrl(proxy.url);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=$range');
          final res = await req.close();
          expect(res.statusCode, 206);
          expect(
            res.headers.value(HttpHeaders.contentRangeHeader),
            'bytes $start-${start + expected.length - 1}/$total',
          );
          expect(await res.expand((bytes) => bytes).toList(), expected);
        }

        await check('0-1', 0, [1, 2]);
        await check('$tail-', tail, [5, 6, 7, 8]);
        await check('-2', total - 2, [7, 8]);
        await check('0-3', 0, [1, 2, 3, 4]);
        expect(offsets, [0, tail]);
        expect(api.authorizations, 1);
      },
    );
  }
  test('旧版服务端拒绝超大影片时提示升级服务端', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = _MediaApi(upstream.port);
    addTearDown(() async {
      api.close();
      await upstream.close(force: true);
    });
    upstream.listen((req) async {
      await req.drain<void>();
      req.response.statusCode = HttpStatus.conflict;
      req.response.add(utf8.encode('偏移或大小超限'));
      await req.response.close();
    });

    await expectLater(
      openRemoteMedia(api, 'sample.mp4', 'mp4'),
      throwsA(
        isA<HttpException>().having(
          (e) => e.message,
          'message',
          contains('升级服务端'),
        ),
      ),
    );
  });

  test('首个请求边收边播，跳转续签并拒绝混用不同版本的媒体', () async {
    const block = 4 * 1024 * 1024;
    const total = 2 * block + 2;
    const deadline = Duration(seconds: 5);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = _MediaApi(upstream.port);
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final offsets = <int>[];
    final release = Completer<void>();
    addTearDown(() async {
      release.complete();
      client.close(force: true);
      api.close();
      await upstream.close(force: true);
    });
    upstream.listen((req) async {
      await req.drain<void>();
      expect(req.uri.path, '/v1/data');
      expect(req.headers.value('x-probe'), isNull);
      final offset = int.parse(req.headers.value('x-offset')!);
      offsets.add(offset);
      final res = req.response;
      final auth = req.headers.value('authorization');
      if (offset != 0 && auth == 'Bearer media-1') {
        res.statusCode = 401;
      } else {
        expect(auth, offset == 0 ? 'Bearer media-1' : 'Bearer media-2');
        res.headers.set('x-total', total);
        res.headers.set('x-version', offset == block ? 'changed' : 'original');
        if (offset == 0) {
          // Leave most of the first block unavailable during the seek.
          res.bufferOutput = false;
          res.add([1, 2]);
          await res.flush();
          await release.future;
          return;
        }
        res.add([3, 4]);
      }
      await res.close();
    });

    final proxy = await openRemoteMedia(
      api,
      'sample.mp4',
      'mp4',
    ).timeout(deadline);
    addTearDown(proxy.close);
    expect(proxy.canTranscode, isFalse);
    Future<HttpClientResponse> range(int offset) async {
      final req = await client.getUrl(proxy.url);
      req.headers.set('Range', 'bytes=$offset-${offset + 1}');
      return req.close();
    }

    final head = await range(0).timeout(deadline);
    expect(await head.expand((x) => x).toList(), [1, 2]);
    final tail = await range(2 * block).timeout(deadline);
    expect(await tail.expand((x) => x).toList(), [3, 4]);
    final changed = await range(block).timeout(deadline);
    expect(changed.statusCode, 502);
    await changed.drain<void>();
    expect(offsets, [0, 2 * block, 2 * block, block]);
    expect(api.authorizations, 2);
  });

  test('按需切换清晰度，播放列表按时长切片并在不同档位间隔离缓存', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final api = _MediaApi(upstream.port);
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final calls = <(String, String)>[];
    addTearDown(() async {
      client.close(force: true);
      api.close();
      await upstream.close(force: true);
    });
    upstream.listen((req) async {
      await req.drain<void>();
      expect(req.headers.value('authorization'), 'Bearer media-1');
      expect(req.headers.value('x-offset'), '0');
      final res = req.response;
      final height = req.headers.value('x-video-height');
      final index = req.headers.value('x-video-segment');
      res.headers.set('x-total', '4');
      res.headers.set('x-version', height == '240' ? 'changed' : 'v1');
      if (height == null) {
        expect(index, isNull);
        res.headers.set('x-video-hls', '1');
        res.add([1, 2, 3, 4]);
      } else {
        calls.add((height, index!));
        res.headers.set('Content-Type', 'video/mp2t');
        res.add([0x47, int.parse(height) ~/ 10, int.parse(index)]);
      }
      await res.close();
    });
    final proxy = await openRemoteMedia(api, 'sample.mp4', 'mp4');
    addTearDown(proxy.close);
    expect(proxy.canTranscode, isTrue);
    Future<HttpClientResponse> get(String path) async {
      final req = await client.getUrl(Uri.parse('${proxy.url}/$path'));
      return req.close();
    }

    final playlist = await get('360/8250/index.m3u8?start=5100');
    expect(
      playlist.headers.contentType?.mimeType,
      'application/vnd.apple.mpegurl',
    );
    final text = await utf8.decoder.bind(playlist).join();
    expect(text, contains('#EXT-X-START:TIME-OFFSET=5.100,PRECISE=YES'));
    expect(text, contains('#EXTINF:0.250,\n2.ts\n#EXT-X-ENDLIST'));
    expect(text, isNot(contains('media-1')));
    for (final missing in [
      '360/8250/3.ts',
      '999/8250/1.ts',
      '360/0/index.m3u8',
    ]) {
      final res = await get(missing);
      expect(res.statusCode, 404);
      await res.drain<void>();
    }
    expect(calls, isEmpty);
    for (final height in [360, 480, 360]) {
      final segment = await get('$height/8250/1.ts');
      expect(segment.headers.contentType?.mimeType, 'video/mp2t');
      expect(await segment.expand((e) => e).toList(), [0x47, height ~/ 10, 1]);
    }
    expect(calls, [('360', '1'), ('480', '1')]);
    final changed = await get('240/8250/0.ts');
    expect(changed.statusCode, 502);
    await changed.drain<void>();
    expect(api.authorizations, 1);
  });
}
