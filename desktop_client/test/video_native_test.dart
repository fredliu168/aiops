import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:xingxun_desktop/video_stream.dart';

void main() {
  final sample = Platform.environment['AIOPS_VIDEO_SMOKE_FILE'];
  final library = Platform.environment['AIOPS_MPV_LIBRARY'];
  test(
    'packaged media engine decodes MP4 from authenticated range bridge',
    () async {
      MediaKit.ensureInitialized(libmpv: library);
      final input = await File(sample!).open();
      final total = await input.length();
      final source = VideoStreamSource(total, (offset) async {
        // Each request owns a file handle, as concurrent seek requests may overlap.
        final file = await File(sample).open();
        try {
          await file.setPosition(offset);
          return await file.read(min(512 * 1024, total - offset));
        } finally {
          await file.close();
        }
      });
      await input.close();
      final uri = await source.start();
      final player = Player(
        configuration: const PlayerConfiguration(vo: 'null'),
      );
      try {
        await player.setVolume(0);
        final duration = player.stream.duration.firstWhere(
          (value) => value > Duration.zero,
        );
        await player.open(Media(uri.toString()));
        expect(
          await duration.timeout(const Duration(seconds: 20)),
          greaterThan(Duration.zero),
        );
        await player.seek(const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(player.state.position, greaterThan(Duration.zero));
      } finally {
        await player.dispose();
        await source.close();
      }
    },
    skip: sample == null || library == null
        ? 'Set AIOPS_VIDEO_SMOKE_FILE and AIOPS_MPV_LIBRARY to verify native decoding'
        : false,
  );
}
