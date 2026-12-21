import 'dart:async';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';
import 'package:xingxun_desktop/music_player.dart' show MusicSource;

import 'files_cross_window_test.dart' show CrossWindowApi, boot, openRow;

class _MusicApi extends CrossWindowApi {
  final downloads = <String>[];
  final pages = <Map<String, Object?>>[];
  Completer<void>? nestedRead;
  bool offline = false;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'transfer') {
      downloads.add((op['file'] as Map)['path'] as String);
      throw StateError('连接已断开');
    }
    if (op['op'] == 'page') {
      pages.add(op);
      if (op['path'] == '唱片库/现场') await nestedRead?.future;
      if (offline) throw StateError('连接已断开');
      final first = op['path'] == '唱片库' && op['after'] == null;
      return {
        if (first) 'next': 'a.mp3',
        'entries': <Map<String, dynamic>>[
          if (op['path'] == '.') ...[
            {'kind': 'dir', 'name': '唱片库'},
            {'kind': 'dir', 'name': '空目录'},
          ] else if (first) ...[
            {'kind': 'link', 'name': 'link.mp3'},
            {'kind': 'file', 'name': 'empty.mp3', 'bytes': 0},
            for (final name in ['a.mp3', '.hidden.mp3', '../bad.mp3', 'a.txt'])
              {'kind': 'file', 'name': name},
          ] else if (op['path'] == '唱片库' && op['after'] == 'a.mp3') ...[
            {'kind': 'file', 'name': 'b.M4A'},
            {'kind': 'dir', 'name': '现场'},
          ] else if (op['path'] == '唱片库/现场')
            {'kind': 'file', 'name': 'a.mp3'},
        ],
      };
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
          {'kind': 'file', 'name': 'empty.mp3', 'bytes': 0},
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
  if (desktop) await _tap(tester, find.byKey(const Key('dock-apps')));
  await tester.tap(
    desktop ? find.byKey(const Key('apps-music')) : find.text('音乐播放器'),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target.hitTestable());
  await tester.pumpAndSettle();
}

void main() {
  final panel = find.byType(MusicPanel);
  final dock = find.byKey(const Key('dock-music'));

  testWidgets('未连接时添加目录打开我的服务器', (tester) async {
    await _offline(tester, desktop: true);
    await _tap(tester, find.text('添加目录'));
    expect(frontDesktopSection.value, 'servers');
    expect(find.text('选择服务器目录'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('添加服务器目录读取全部分页，递归时按完整路径去重，不预先下载', (tester) async {
    final api = _MusicApi();
    await boot(tester, api);
    await _tap(tester, find.byKey(const Key('dock-apps')));
    await _tap(tester, find.byKey(const Key('apps-music')));
    final player = tester.widget<MusicPanel>(panel).player;
    for (final recursive in [false, true]) {
      await _tap(tester, find.text('添加目录'));
      expect(find.text('选择服务器目录'), findsOneWidget);
      await _tap(tester, find.text('唱片库'));
      if (recursive) await _tap(tester, find.text('包含子目录'));
      await _tap(tester, find.text('添加此目录'));
      expect(find.byType(MacDialog), findsNothing);
      expect(
        player.tracks.map((t) => t.path),
        unorderedEquals([
          '唱片库/a.mp3',
          '唱片库/b.M4A',
          if (recursive) '唱片库/现场/a.mp3',
        ]),
      );
      expect(
        player.tracks.map((t) => t.source),
        everyElement(MusicSource.remote),
      );
      expect(api.pages.any((p) => p['path'] == '唱片库/现场'), recursive);
      expect(player.playing, isFalse);
      expect(api.downloads, isEmpty);
    }
    expect(api.pages.map((p) => p['hide_hidden']), everyElement(true));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('目录读取失败可重试，空目录和取消不影响已有列表', (tester) async {
    final api = _MusicApi();
    await boot(tester, api);
    await _tap(tester, find.byKey(const Key('dock-apps')));
    await _tap(tester, find.byKey(const Key('apps-music')));
    final player = tester.widget<MusicPanel>(panel).player;
    final original = player.tracks.toList();
    api.offline = true;
    await _tap(tester, find.text('添加目录'));
    api.offline = false;
    await _tap(tester, find.text('重试'));
    await _tap(tester, find.text('空目录'));
    final add = find.widgetWithText(FilledButton, '添加此目录');
    expect(tester.widget<FilledButton>(add).onPressed, isNull);
    await _tap(tester, find.byTooltip('上一级'));
    await _tap(tester, find.text('唱片库'));
    await _tap(tester, find.text('取消'));
    expect(find.byType(MacDialog), findsNothing);
    expect(player.tracks, original);
    expect(api.downloads, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('扫描子目录时取消或断线不加入部分曲目，重试成功后一次加入', (tester) async {
    final api = _MusicApi();
    await boot(tester, api);
    await _tap(tester, find.byKey(const Key('dock-apps')));
    await _tap(tester, find.byKey(const Key('apps-music')));
    final player = tester.widget<MusicPanel>(panel).player;
    final original = player.tracks.toList();
    for (final cancel in [true, false]) {
      await _tap(tester, find.text('添加目录'));
      await _tap(tester, find.text('唱片库'));
      await _tap(tester, find.text('包含子目录'));
      api.nestedRead = Completer<void>();
      await tester.tap(find.text('添加此目录'));
      await tester.pump();
      expect(find.text('正在扫描子目录…'), findsOneWidget);
      if (cancel) {
        await _tap(tester, find.text('取消'));
      } else {
        api.offline = true;
      }
      api.nestedRead!.complete();
      await tester.pumpAndSettle();
      expect(player.tracks, original);
    }
    expect(find.text('/唱片库/现场'), findsOneWidget);
    api.offline = false;
    await _tap(tester, find.text('重试'));
    expect(player.tracks.map((t) => t.path), [
      '唱片库/a.mp3',
      '唱片库/b.M4A',
      '唱片库/现场/a.mp3',
    ]);
    expect(api.downloads, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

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
    expect(dock, findsNothing);
    await _tap(tester, find.byKey(const Key('dock-apps')));
    await _tap(tester, find.byKey(const Key('apps-music')));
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
