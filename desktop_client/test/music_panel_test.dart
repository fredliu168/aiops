import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot, openRow;

class _MusicApi extends CrossWindowApi {
  final downloads = <String>[];

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'transfer') {
      downloads.add((op['file'] as Map)['path'] as String);
      throw StateError('连接已断开');
    }
    if (op['op'] != 'home') return super.call(op, prefix: prefix);
    return {
      'workspace': '',
      'home_label': '/data',
      'entries': <Map<String, dynamic>>[
        if (op['path'] == '.')
          {'kind': 'dir', 'name': 'album'}
        else ...[
          {'kind': 'dir', 'name': 'folder.wav'},
          {'kind': 'link', 'name': 'link.mp3'},
          for (final name in ['b.MP3', '../bad.mp3', 'movie.mp4', 'a.flac'])
            {'kind': 'file', 'name': name, 'bytes': 42},
        ],
      ],
    };
  }
}

Future<void> _offline(WidgetTester tester, {required bool desktop}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({'ui.desktop': desktop});
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
  await tester.tap(
    desktop ? find.byKey(const Key('dock-music')) : find.text('音乐播放器'),
  );
  await tester.pumpAndSettle();
}

void main() {
  final panel = find.byType(MusicPanel);
  final dock = find.byKey(const Key('dock-music'));

  testWidgets('离线播放器可缩到最小，最小化保留列表，退出后重开', (tester) async {
    await _offline(tester, desktop: true);
    final player = tester.widget<MusicPanel>(panel).player;
    expect(player.tracks, hasLength(2));
    await tester.tap(find.byTooltip('从列表移除').last);
    await tester.pumpAndSettle();
    expect(player.tracks, hasLength(1));

    final handle = find.byKey(const Key('resize-0-1.0-1.0'));
    await tester.dragFrom(tester.getCenter(handle), const Offset(-640, -430));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const Key('desktop-window-0'))),
      const Size(420, 280),
    );
    await tester.tap(find.byTooltip('最小化'));
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    await tester.tap(dock);
    await tester.pumpAndSettle();
    expect(tester.widget<MusicPanel>(panel).player, same(player));
    expect(player.tracks, hasLength(1));

    await tester.tap(
      dock,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('退出').hitTestable());
    await tester.pumpAndSettle();
    expect(find.byType(MusicPanel, skipOffstage: false), findsNothing);
    await tester.tap(dock);
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('侧栏无需服务器即可打开音乐，确认后清空列表', (tester) async {
    await _offline(tester, desktop: false);
    final player = tester.widget<MusicPanel>(panel).player;
    tester.view.physicalSize = const Size(648, 356);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('清空列表'));
    await tester.pumpAndSettle();
    expect(player.tracks, isNotEmpty);
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(player.tracks, isEmpty);
    expect(player.current, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('双击音频复用播放器，只读取选中曲目，队列仅含同目录有效音频', (tester) async {
    final api = _MusicApi();
    await boot(tester, api);
    await openRow(tester, find.widgetWithText(ListTile, 'album'));
    await tester.pumpAndSettle();
    final track = find.widgetWithText(ListTile, 'b.MP3');
    await tester.tap(track);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(track);
    await tester.pumpAndSettle();
    final player = tester.widget<MusicPanel>(panel).player;
    expect(player.tracks.map((t) => t.name), ['a.flac', 'b.MP3']);
    expect(player.current?.name, 'b.MP3');
    expect(player.failed, isTrue);
    expect(api.downloads, ['album/b.MP3']);

    await tester.tap(find.byKey(const Key('dock-files')));
    await tester.pumpAndSettle();
    await openRow(tester, find.widgetWithText(ListTile, 'a.flac'));
    await tester.pumpAndSettle();
    expect(frontDesktopSection.value, 'music');
    expect(tester.widget<MusicPanel>(panel).player, same(player));
    expect(player.current?.name, 'a.flac');
    expect(player.tracks, hasLength(2));
    expect(api.downloads, ['album/b.MP3', 'album/a.flac']);
    await tester.pumpWidget(const SizedBox());
  });
}
