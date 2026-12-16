import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

Map<String, dynamic> _photo(String name) => {
  'kind': 'file',
  'name': name,
  'bytes': 68,
};

class _PagedAlbum extends Fake implements ServerApi {
  final pages = <(String, String?)>[];
  final thumbnails = <String>[];
  final downloads = <String>[];
  final holdImages = Completer<void>();
  var nextPage = Completer<Map<String, dynamic>>();
  final List<String> preview;

  _PagedAlbum({this.preview = const []});

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'transfer') {
      downloads.add((op['file'] as Map)['path'] as String);
      await holdImages.future;
      throw StateError('原图请求已结束');
    }
    final path = op['path'] as String;
    if (op['op'] == 'thumbnail') {
      thumbnails.add(path);
      if (path == 'other/fresh.png') {
        return {
          'data': 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=',
        };
      }
      await holdImages.future;
      throw StateError('缩略图请求已结束');
    }
    if (op['op'] != 'page') throw StateError('意外请求 $op');
    final after = op['after'] as String?;
    expect(op['folder_preview'], after == null ? isTrue : isNull);
    pages.add((path, after));
    if (path == '.') {
      return {
        'entries': [
          {'kind': 'dir', 'name': 'album'},
          {'kind': 'dir', 'name': 'other'},
        ],
      };
    }
    if (path == 'other' || path == 'album/zz') {
      return {
        'entries': [_photo('fresh.png')],
      };
    }
    if (after != null) return nextPage.future;
    return {
      if (preview.isNotEmpty) 'folder_preview': preview,
      'entries': [
        for (var i = 0; i < 100; i++)
          _photo('P${i.toString().padLeft(3, '0')}.jpg'),
      ],
      'next': 'P099.jpg',
    };
  }
}

// 第二页、图片下载和动画都可能仍在进行，不能等到所有任务完成才检查界面。
Future<void> _render(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Future<_PagedAlbum> _open(
  WidgetTester tester, {
  List<String> preview = const [],
}) async {
  final api = _PagedAlbum(preview: preview);
  await tester.pumpWidget(
    MaterialApp(
      home: ServerGalleryPanel(api: api, serverName: '测试服务器'),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('gallery-folder-album')));
  await _render(tester);
  expect(api.pages.last, ('album', 'P099.jpg'));
  expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
  expect(_images(tester), hasLength(100));
  return api;
}

List<GalleryImage> _images(WidgetTester tester) => tester
    .widget<ImageBrowserPanel>(find.byType(ImageBrowserPanel))
    .initialImages;

Future<void> _close(WidgetTester tester, _PagedAlbum api) async {
  await tester.pumpWidget(const SizedBox.shrink());
  if (!api.holdImages.isCompleted) api.holdImages.complete();
  await tester.pump();
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets('首批图片先显示，切换同级目录不等待旧分页或缩略图', (tester) async {
    final api = await _open(tester);
    expect(api.thumbnails, hasLength(2));
    expect(api.downloads, isEmpty);
    await tester.tap(find.byKey(const Key('gallery-sibling-other')));
    await _render(tester);
    expect(_images(tester).single.name, 'fresh.png');
    expect(api.thumbnails.last, 'other/fresh.png');
    expect(api.holdImages.isCompleted, isFalse);

    api.nextPage.complete({
      'entries': [_photo('late.png')],
      'next': 'late.png',
    });
    api.holdImages.complete();
    await _render(tester);
    expect(_images(tester).single.name, 'fresh.png');
    expect(api.pages, [
      ('.', null),
      ('album', null),
      ('album', 'P099.jpg'),
      ('other', null),
    ]);
    expect(api.thumbnails, hasLength(3));
    await _close(tester, api);
  });

  testWidgets('续页到达时保持大图和当前选择，避免重新下载同一张图', (tester) async {
    final api = await _open(tester);
    await tester.tap(find.byTooltip('大图'));
    await _render(tester);
    await tester.tap(find.byTooltip('下一张'));
    await _render(tester);
    expect(find.text('P001.jpg'), findsOneWidget);
    expect(api.downloads.last, 'album/P001.jpg');
    final downloads = List.of(api.downloads);
    final thumbnails = List.of(api.thumbnails);

    // 服务端按字节排序，续页里的小写名称按客户端的显示顺序可能排在前面。
    api.nextPage.complete({
      'entries': [_photo('a.png')],
    });
    await _render(tester);
    expect(_images(tester), hasLength(101));
    expect(find.byKey(const Key('gallery-strip')), findsOneWidget);
    expect(find.text('P001.jpg'), findsOneWidget);
    expect(api.downloads, downloads);
    expect(api.thumbnails.where(thumbnails.contains), thumbnails);
    await _close(tester, api);
  });

  testWidgets('播放中继续接收分页，排序变化后仍返回正在播放的图片', (tester) async {
    final api = await _open(tester);
    await tester.tap(find.byTooltip('播放幻灯片'));
    await _render(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await _render(tester);
    expect(find.text('2 / 100'), findsOneWidget);
    api.nextPage.complete({
      'entries': [_photo('a.png')],
    });
    await _render(tester);
    expect(find.text('3 / 101'), findsOneWidget);
    expect(api.downloads.last, 'album/P001.jpg');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await _render(tester);
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    expect(find.text('3 / 101'), findsOneWidget);
    await _close(tester, api);
  });

  testWidgets('续页读取失败时仍能浏览首批图片并重试', (tester) async {
    final api = await _open(tester);
    final first = _images(tester).first;
    api.nextPage.completeError(StateError('连接中断'));
    await _render(tester);
    expect(_images(tester), hasLength(100));
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    api.nextPage = Completer<Map<String, dynamic>>()
      ..complete({
        'entries': [_photo('z.png')],
      });
    await tester.tap(find.text('重试'));
    await _render(tester);
    expect(_images(tester), hasLength(101));
    expect(_images(tester).first, same(first));
    expect(api.pages.where((page) => page == ('album', null)), hasLength(1));
    expect(
      _images(tester).where((photo) => photo.name == 'z.png'),
      hasLength(1),
    );
    expect(find.text('重试'), findsNothing);
    await _close(tester, api);
  });

  testWidgets('首批目录预览允许直接进入排在后面的子目录，忽略隐藏和越界路径', (tester) async {
    final api = await _open(
      tester,
      preview: ['zz', '..', 'bad/name', '.private'],
    );
    for (final name in ['..', 'bad/name', '.private']) {
      expect(find.byKey(ValueKey('gallery-folder-$name')), findsNothing);
    }
    await tester.tap(find.byKey(const Key('gallery-folder-zz')));
    await _render(tester);
    expect(api.pages.last, ('album/zz', null));
    expect(_images(tester).single.name, 'fresh.png');
    api.nextPage.complete({'entries': []});
    await _close(tester, api);
  });

  testWidgets('后续分页遇到预览过的目录时只显示一次', (tester) async {
    final api = await _open(tester, preview: ['zz']);
    api.nextPage.complete({
      'entries': [
        {'kind': 'dir', 'name': 'zz'},
        {'kind': 'dir', 'name': 'zzz'},
      ],
    });
    await _render(tester);
    expect(find.byKey(const Key('gallery-folder-zz')), findsOneWidget);
    expect(find.byKey(const Key('gallery-folder-zzz')), findsOneWidget);
    await _close(tester, api);
  });

  testWidgets('加载途中可输入工作区路径跳转，拒绝向上穿越目录', (tester) async {
    final api = await _open(tester);
    await tester.tap(find.byTooltip('转到目录'));
    await _render(tester);
    final field = find.byKey(const Key('gallery-location'));
    await tester.enterText(field, '/../outside');
    await tester.tap(find.text('前往'));
    await tester.pump();
    expect(find.text('请输入工作目录内的路径'), findsOneWidget);
    expect(api.pages, hasLength(3));
    await tester.enterText(field, '/other/');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await _render(tester);
    expect(api.pages.last, ('other', null));
    expect(_images(tester).single.name, 'fresh.png');
    api.nextPage.complete({'entries': []});
    await _close(tester, api);
  });
}
