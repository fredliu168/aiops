import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot, settle;

class _WorkspaceApi extends CrossWindowApi {
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'home') {
      return {
        'home_label': '/data',
        'workspace': 'work',
        'entries': <Map<String, dynamic>>[
          if (op['path'] == '.') ...[
            {'kind': 'dir', 'name': 'work'},
            {'kind': 'dir', 'name': 'work-other'},
          ],
          if (op['path'] == 'work') {'kind': 'dir', 'name': 'album'},
          if (op['path'] == 'work/album') ...[
            {'kind': 'dir', 'name': 'archive'},
            {'kind': 'file', 'name': 'a.txt', 'bytes': 0},
          ],
        ],
      };
    }
    return super.call(op, prefix: prefix);
  }
}

Future<_WorkspaceApi> _openAlbum(WidgetTester tester) async {
  final api = _WorkspaceApi();
  await boot(tester, api);
  for (final name in ['work', 'album']) {
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, name),
        matching: find.byTooltip('打开'),
      ),
    );
    await tester.pumpAndSettle();
  }
  return api;
}

Future<void> _dropFile(WidgetTester tester, Finder target) async {
  final from = tester.getRect(find.widgetWithText(ListTile, 'a.txt'));
  final to = tester.getCenter(target);
  final gesture = await tester.startGesture(
    Offset(from.left + 80, from.center.dy),
  );
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.moveTo(Offset(from.left + 175, from.center.dy));
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.moveTo(to);
  await tester.pump(const Duration(milliseconds: 80));
  await gesture.up();
  await settle(tester);
}

void main() {
  testWidgets('移动请求的源路径和目标路径都相对于工作目录', (tester) async {
    final api = await _openAlbum(tester);
    await _dropFile(tester, find.widgetWithText(ListTile, 'archive'));
    expect(api.moved, {'album/a.txt': 'album/archive'});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('禁止拖到工作区外，允许拖到工作目录根部', (tester) async {
    final api = await _openAlbum(tester);
    await _dropFile(tester, find.text('全部文件').first);
    await _dropFile(tester, find.text('work-other'));
    expect(api.moved, isEmpty);
    await _dropFile(tester, find.text('工作目录').first);
    expect(api.calls.where((op) => op['op'] == 'move').single, {
      'op': 'move',
      'path': 'album/a.txt',
      'target': '.',
    });
    await tester.pumpWidget(const SizedBox());
  });
}
