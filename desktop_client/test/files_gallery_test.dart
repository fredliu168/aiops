import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_cross_window_test.dart'
    show boot, filesWindows, openRow, windowId;

class _Network extends HttpOverrides {}

class _GalleryApi extends ServerApi {
  _GalleryApi([int port = 0])
    : super(
        ServerProfile(
          id: 'test',
          name: 'test',
          origin: 'http://127.0.0.1:$port',
        ),
        '00' * 32,
      );

  final downloads = <String>[];
  final pages = <String>[];
  bool online = false;

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  void shutdown() => super.close();

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'transfer') {
      final file = op['file'] as Map;
      downloads.add(file['path'] as String);
      if (!online) throw StateError('连接已断开');
      return {'token': 'gallery'};
    }
    if (op['op'] == 'page') {
      pages.add(op['path'] as String);
      return {
        'entries': [
          if (op['path'] == 'album/folder.png')
            {'kind': 'file', 'name': 'nested.jpg', 'bytes': 42},
        ],
      };
    }
    if (op['op'] != 'home') return <String, dynamic>{};
    return {
      'workspace': 'work',
      'home_label': '/data',
      'entries': <Map<String, dynamic>>[
        if (op['path'] == '.') ...[
          {'kind': 'dir', 'name': 'work'},
          {'kind': 'file', 'name': 'outside.jpg'},
        ] else if (op['path'] == 'work')
          {'kind': 'dir', 'name': 'album'}
        else ...[
          {'kind': 'dir', 'name': 'folder.png'},
          {'kind': 'link', 'name': 'link.jpg'},
          for (final name in [
            'a.PNG',
            'c.webp',
            'b.jpg',
            'readme.txt',
            '../bad.png',
          ])
            {'kind': 'file', 'name': name, 'bytes': 42},
        ],
      ],
    };
  }
}

Future<void> _openAlbum(WidgetTester tester, _GalleryApi api) async {
  await boot(tester, api);
  expect(find.byTooltip('浏览图片'), findsNothing);
  for (final dir in ['work', 'album']) {
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, dir),
        matching: find.byTooltip('打开'),
      ),
    );
    await tester.pumpAndSettle();
  }
  expect(api.downloads, isEmpty);
}

void main() {
  testWidgets('远程图片按当前文件顺序打开，跳过目录、链接和无效文件名', (tester) async {
    final api = _GalleryApi();
    addTearDown(api.shutdown);
    await _openAlbum(tester, api);
    await tester.tap(find.byTooltip('排序'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('降序'));
    await tester.pumpAndSettle();
    await openRow(tester, find.widgetWithText(ListTile, 'b.jpg'));
    final panel = tester.widget<ImageBrowserPanel>(
      find.byType(ImageBrowserPanel),
    );
    expect(panel.startInGrid, isFalse);
    expect(panel.initialImages.map((i) => i.name), [
      'c.webp',
      'b.jpg',
      'a.PNG',
    ]);
    expect(panel.initialIndex, 1);
    expect(panel.initialImages[1].path, '/data/work/album/b.jpg');
    expect(api.downloads, contains('album/b.jpg'));
    await tester.tap(find.byTooltip('下一张'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byType(ImageBrowserPanel),
        matching: find.text('a.PNG'),
      ),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('gallery-slideshow')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('gallery-slideshow')), findsNothing);
    expect(find.byKey(const Key('gallery-strip')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('文件管理复用已最小化的 Dock 图库，切换图片和网格后仍可浏览相对目录', (tester) async {
    final api = _GalleryApi();
    addTearDown(api.shutdown);
    await _openAlbum(tester, api);
    await tester.tap(find.byKey(const Key('dock-apps')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('apps-image-viewer')));
    await tester.pumpAndSettle();
    final gallery = find.byType(ServerGalleryPanel, skipOffstage: false);
    final state = tester.state(gallery);
    await tester.tap(find.byTooltip('最小化').hitTestable().last);
    await tester.pumpAndSettle();
    expect(find.byType(ServerGalleryPanel), findsNothing);

    for (final name in ['b.jpg', 'c.webp']) {
      await tester.tap(find.byKey(const Key('dock-files')));
      await tester.pumpAndSettle();
      await openRow(tester, find.widgetWithText(ListTile, name));
      await tester.pumpAndSettle();
      expect(frontDesktopSection.value, 'image-viewer');
      expect(tester.state(gallery), same(state));
      expect(find.byType(FileImageWindow), findsNothing);
      expect(find.byKey(const Key('gallery-strip')), findsOneWidget);
      expect(
        find.descendant(of: gallery, matching: find.text(name)),
        findsOneWidget,
      );
    }

    await tester.tap(find.byKey(const Key('dock-files')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('浏览图片'));
    await tester.pumpAndSettle();
    expect(tester.state(gallery), same(state));
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    expect(
      find.image(const AssetImage('assets/macos-icons/image-viewer.png')),
      findsOneWidget,
    );
    expect(api.pages, ['.'], reason: '文件管理已有当前目录，不重复请求');
    await tester.tap(find.byKey(const Key('gallery-folder-folder.png')));
    await tester.pumpAndSettle();
    expect(find.text('nested.jpg'), findsWidgets);
    await tester.tap(
      find.descendant(of: gallery, matching: find.byTooltip('上一级')),
    );
    await tester.pumpAndSettle();
    expect(api.pages, ['.', 'album/folder.png', 'album']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('展开目录树时窄窗口仍能上传、下载和浏览图片', (tester) async {
    final api = _GalleryApi();
    addTearDown(api.shutdown);
    await _openAlbum(tester, api);
    await tester.tap(find.text('readme.txt'));
    await tester.pumpAndSettle();
    final handle = find.byKey(
      ValueKey('resize-${windowId(tester, 0)}-1.0-1.0'),
    );
    final width = tester.getSize(filesWindows()).width;
    await tester.dragFrom(tester.getCenter(handle), Offset(510 - width, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('目录树'));
    await tester.pumpAndSettle();
    expect(find.text('个人收藏'), findsOneWidget);
    for (final label in ['上传文件', '下载所选', '浏览图片', '文件管理操作']) {
      expect(find.byTooltip(label).hitTestable(), findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄窗口可打开远程缩略图，关闭文件管理后仍能读取并校验图片', (tester) async {
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=',
    );
    late HttpServer server;
    late _GalleryApi api;
    var total = png.length;
    var version = 'v1';
    var chunks = 0;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        final probe = request.headers.value('x-probe') == '1';
        request.response.headers.set('x-total', total);
        request.response.headers.set('x-version', probe ? 'v1' : version);
        if (!probe) {
          chunks++;
          request.response.add(png);
        }
        await request.response.close();
      });
      api = HttpOverrides.runWithHttpOverrides(
        () => _GalleryApi(server.port),
        _Network(),
      );
    });
    addTearDown(() async {
      api.shutdown();
      await server.close(force: true);
    });
    await _openAlbum(tester, api);
    final handle = find.byKey(
      ValueKey('resize-${windowId(tester, 0)}-1.0-1.0'),
    );
    await tester.dragFrom(tester.getCenter(handle), const Offset(-640, -430));
    await tester.pumpAndSettle();
    expect(tester.getSize(filesWindows()), const Size(420, 280));
    await tester.tap(find.byTooltip('浏览图片'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gallery-grid')), findsOneWidget);
    final panel = tester.widget<ImageBrowserPanel>(
      find.byType(ImageBrowserPanel),
    );
    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('关闭')),
    );
    await tester.pumpAndSettle();
    expect(filesWindows(), findsNothing);
    expect(find.byType(ServerGalleryPanel), findsOneWidget);
    api.online = true;
    api.downloads.clear();
    await tester.runAsync(() async {
      final read = panel.initialImages.first.read;
      expect(await read(), png);
      expect(api.downloads, ['album/a.PNG']);
      total = galleryImageLimit + 1;
      await expectLater(read(), throwsStateError);
      expect(chunks, 1, reason: '探测到大小超限时，不下载文件内容');
      total = png.length + 1;
      await expectLater(read(), throwsStateError);
      total = png.length;
      version = 'v2';
      await expectLater(read(), throwsStateError);
      expect(api.downloads, ['album/a.PNG'], reason: '重复读取应复用传输令牌');
    });
    await tester.pumpWidget(const SizedBox());
  });
}
