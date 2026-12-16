import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/media_stream.dart';

void main() {
  const total = 15;
  const block = 4;
  const deadline = Duration(seconds: 5);
  late MediaStreamServer server;
  late HttpClient client;
  late List<int> reads;

  List<int> bytes(int offset) =>
      List.generate(min(block, total - offset), (i) => offset + i);

  Future<void> start({
    Stream<List<int>> Function(int)? source,
    Stream<List<int>>? initial,
    int length = total,
  }) async {
    reads = [];
    server = await MediaStreamServer.open('mp4', length, block, (offset) {
      reads.add(offset);
      return source?.call(offset) ?? Stream.value(bytes(offset));
    }, initial: initial);
    client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() async {
      client.close(force: true);
      await server.close();
    });
  }

  Future<HttpClientResponse> request(String range) async {
    final req = await client.getUrl(server.url);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$range');
    return req.close();
  }

  Future<void> check(String range, List<int> expected) async {
    final res = await request(range);
    expect(res.statusCode, 206);
    expect(
      res.headers.value(HttpHeaders.contentRangeHeader),
      'bytes ${expected.first}-${expected.last}/$total',
    );
    expect(await res.expand((v) => v).toList(), expected);
  }

  test('HEAD, invalid ranges and two-byte probes do not prefetch', () async {
    await start();
    final head = await (await client.headUrl(server.url)).close();
    expect(head.contentLength, total);
    await head.drain<void>();
    final invalid = await request('15-');
    expect(invalid.statusCode, 416);
    expect(invalid.headers.value(HttpHeaders.contentRangeHeader), 'bytes */15');
    await invalid.drain<void>();
    expect(reads, isEmpty);
    await check('0-1', [0, 1]);
    expect(reads, [0]);
  });

  test('the first download is reused for the probe and playback', () async {
    await start(initial: Stream.value(bytes(0)));
    await check('0-1', [0, 1]);
    await check('0-5', [0, 1, 2, 3, 4, 5]);
    expect(reads, [4]);
  });

  test('cross-block reads and seeks start at the missing byte', () async {
    await start();
    await check('0-1', [0, 1]);
    await check('3-5', [3, 4, 5]);
    await check('-2', [13, 14]);
    await check('12-', [12, 13, 14]);
    expect(reads, [0, 4, 13, 12]);
  });

  test(
    'tail metadata lookup does not evict the beginning of the movie',
    () async {
      await start();
      await check('0-1', [0, 1]);
      await check('-2', [13, 14]);
      await check('0-3', [0, 1, 2, 3]);
      expect(reads, [0, 13]);
    },
  );

  test('in-flight readers share bytes before the source finishes', () async {
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    await start(
      source: (offset) async* {
        yield [0, 1];
        await release.future;
        yield [2, 3];
      },
    );
    final response = await request('0-3').timeout(deadline);
    final body = StreamIterator(response.expand((part) => part));
    expect(await body.moveNext().timeout(deadline), isTrue);
    expect(body.current, 0);
    // A second AVPlayer request can finish while the first one is still active.
    await check('0-1', [0, 1]).timeout(deadline);
    expect(reads, [0]);
    release.complete();
    for (final byte in [1, 2, 3]) {
      expect(await body.moveNext(), isTrue);
      expect(body.current, byte);
    }
    expect(await body.moveNext(), isFalse);
  });

  test('a failed source can be retried at the same offset', () async {
    await start(
      source: (offset) => reads.length == 1
          ? Stream.error(const HttpException('upstream unavailable'))
          : Stream.value(bytes(offset)),
    );
    final failed = await request('7-9');
    expect(failed.statusCode, 502);
    await failed.drain<void>();
    await check('7-9', [7, 8, 9]);
    expect(reads, [7, 7]);
  });

  test(
    'a long request reads one block ahead while the first is pending',
    () async {
      final nextStarted = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await start(
        source: (offset) async* {
          if (offset == 0) {
            yield [0, 1, 2];
            await release.future;
            yield [3];
          } else {
            if (offset == 4) nextStarted.complete();
            yield bytes(offset);
          }
        },
      );
      final result = check('0-11', List.generate(12, (i) => i));
      await nextStarted.future.timeout(deadline);
      expect(reads, [0, 4]);
      release.complete();
      await result;
      expect(reads, [0, 4, 8]);
    },
  );

  test(
    'disconnecting a long range does not fetch the rest of the movie',
    () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await start(
        length: 32 * block,
        source: (offset) async* {
          if (offset == 0) {
            yield [0, 1];
            await release.future;
            yield [2, 3];
          } else {
            await Future<void>.delayed(Duration.zero);
            yield List.generate(block, (i) => offset + i);
          }
        },
      );
      final response = await request('0-').timeout(deadline);
      final body = StreamIterator(response);
      expect(await body.moveNext().timeout(deadline), isTrue);
      client.close(force: true);
      await body.cancel();
      // Seek via another connection. The old reader should not continue downloading
      // the skipped part while the replacement request is playing.
      client = HttpClient()..findProxy = (_) => 'DIRECT';
      final tail = await request('96-').timeout(deadline);
      release.complete();
      expect(
        await tail.expand((part) => part).toList(),
        List.generate(32, (i) => 96 + i),
      );
      expect(reads.where((offset) => offset < 96).length, lessThanOrEqualTo(3));
    },
  );

  test('closing playback cancels the pending source', () async {
    final cancelled = Completer<void>();
    final source = StreamController<List<int>>(onCancel: cancelled.complete);
    await start(source: (_) => source.stream);
    source.add([0, 1]);
    await check('0-1', [0, 1]).timeout(deadline);
    await server.close();
    await cancelled.future.timeout(deadline);
    await source.close();
    expect(reads, [0]);
  });
}
