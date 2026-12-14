import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_rename_test.dart' show RenameApi, openFiles;

class VideoApi extends RenameApi {
  final probe = Completer<dynamic>();
  @override
  String? get adminUsername => 'admin';
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    if (operation['op'] == 'range') {
      calls.add(operation);
      return probe.future;
    }
    final reply = await super.call(operation, prefix: prefix);
    if (operation['op'] == 'home' || operation['op'] == 'page') {
      reply['entries'][1]['name'] = 'movie.MP4';
    }
    return reply;
  }
}

void main() {
  testWidgets(
    'administrator video opens immediately and closing cancels delayed initialization',
    (tester) async {
      final api = VideoApi();
      await openFiles(tester, api);
      final file = find.text('movie.MP4').last;
      await tester.tap(file);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(file);
      await tester.pump();
      expect(find.byType(VideoReaderWindow), findsOneWidget);
      expect(
        api.calls.where((op) => op['op'] == 'range').single['probe'],
        true,
      );
      await tester.pumpWidget(const SizedBox());
      api.probe.complete({'data': '', 'total': 100, 'version': 'v1'});
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.takeException(), isNull);
    },
  );
}
