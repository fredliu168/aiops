import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/video_stream.dart';

void main() {
  test('video ranges seek without downloading the whole file and reject unknown URLs', () async {
    final offsets = <int>[];
    final source = VideoStreamSource(12000, (offset) async {
      offsets.add(offset);
      return Uint8List.fromList(List.generate(100, (i) => (offset + i) % 256));
    });
    final uri = await source.start();
    final client = HttpClient();
    try {
      final request = await client.getUrl(uri);
      request.headers.set('range', 'bytes=9000-9149');
      final response = await request.close();
      expect(response.statusCode, 206);
      expect(response.headers.value('content-range'), 'bytes 9000-9149/12000');
      final bytes = await response.fold<List<int>>(
        [],
        (all, chunk) => all..addAll(chunk),
      );
      expect(bytes, List.generate(150, (i) => (9000 + i) % 256));
      expect(offsets, [9000, 9100]);
      final head = await (await client.openUrl('HEAD', uri)).close();
      expect(head.contentLength, 12000);
      await head.drain<void>();
      expect(offsets.length, 2);
      final missing = await (await client.getUrl(uri.replace(path: '/wrong')))
          .close();
      expect(missing.statusCode, 404);
      await missing.drain<void>();
      final invalid = await client.getUrl(uri);
      invalid.headers.set('range', 'bytes=12000-');
      final rejected = await invalid.close();
      expect(rejected.statusCode, 416);
      await rejected.drain<void>();
    } finally {
      client.close(force: true);
      await source.close();
    }
  });
}
