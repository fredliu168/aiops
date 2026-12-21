import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp();
  });
  tearDown(() => root.delete(recursive: true));

  test('invalid names and incomplete downloads never publish files', () async {
    for (final name in ['../bad', '/absolute', 'unfinished']) {
      final clip = DesktopFileClipboard(
        (message) async {
          if (message['op'] == 'copy') {
            return {
              'files': [
                {'name': name, 'size': 4},
              ],
            };
          }
          expect(name, 'unfinished');
          return {'data': ''};
        },
        cache: () async => root,
        publish: (_) async => fail('unexpected publish'),
      );
      await expectLater(clip.download((_, _) {}), throwsStateError);
      expect(root.listSync(), isEmpty);
      await expectLater(clip.upload([root.path], (_, _) {}), throwsStateError);
    }
  });

  test('round trip with native helper and private macOS pasteboard', () async {
    final source = await File('../src/mac_desktop_helper.swift').readAsString();
    final swift = File('${root.path}/probe.swift');
    await swift.writeAsString('''
import AppKit
func emitControl(_ result: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: result)
    FileHandle.standardOutput.write(data + Data([10]))
}
${source.substring(source.indexOf('final class DesktopFileClipboard'), source.indexOf('final class InputHandler'))}
let board = NSPasteboard.withUniqueName()
var uploaded: [NSURL] = []
let clip = DesktopFileClipboard(board: board) { code in
    if code == 9 {
        uploaded = board.readObjects(forClasses: [NSURL.self]) as! [NSURL]
    } else {
        board.clearContents()
        precondition(board.writeObjects(uploaded))
    }
}
while let line = readLine() {
    clip.handle(try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any])
}
board.releaseGlobally()
''');
    final process = await Process.start(
      'xcrun',
      ['swift', swift.path],
      environment: {'TMPDIR': root.path},
    );
    final errors = process.stderr.transform(utf8.decoder).join();
    final lines = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    addTearDown(() async {
      await process.stdin.close();
      expect(await process.exitCode, 0, reason: await errors);
      await lines.cancel();
    });
    final published = <String>[];
    final clip = DesktopFileClipboard(
      (message) async {
        process.stdin.writeln(jsonEncode({'id': 1, ...message}));
        if (!await lines.moveNext()) fail(await errors);
        final reply = jsonDecode(lines.current) as Map<String, dynamic>;
        expect(reply['error'], isNull);
        return reply;
      },
      cache: () async => root,
      publish: (paths) async {
        published.addAll(paths);
        return true;
      },
    );
    final bytes = List.generate(
      DesktopFileClipboard.chunkSize + 19,
      (i) => i % 256,
    );
    final first = await File('${root.path}/中文 1.bin').writeAsBytes(bytes);
    final second = await File('${root.path}/empty').create();
    final progress = <int>[];
    expect(
      await clip.upload([
        first.path,
        second.path,
      ], (done, _) => progress.add(done)),
      2,
    );
    expect(progress, [DesktopFileClipboard.chunkSize, bytes.length]);
    expect(await clip.download((_, _) {}), 2);
    expect(File(published.first).uri.pathSegments.last, '中文 1.bin');
    expect(await File(published.first).readAsBytes(), bytes);
    expect(await File(published.last).length(), 0);
  }, skip: !Platform.isMacOS);
}
