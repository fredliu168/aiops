import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

class _GalleryApi extends Fake implements ServerApi {
  final pages = <Map<String, Object?>>[];
  final downloads = <String>[];
  String rootImage = 'cover.jpg';
  FutureOr<Map<String, dynamic>> Function()? onAlbum;

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'thumbnail') {
      downloads.add(op['path'] as String);
      throw StateError('图片暂时无法读取');
    }
    if (op['op'] == 'transfer') {
      downloads.add((op['file'] as Map)['path'] as String);
      throw StateError('图片暂时无法读取');
    }
    if (op['op'] == 'home') {
      return {'workspace': '', 'home_label': '/data', 'entries': []};
    }
    if (op['op'] != 'page') return <String, dynamic>{};
    pages.add(op);
    if (op['path'] == 'album') {
      if (onAlbum != null) return onAlbum!();
      return {
        'entries': <Map<String, dynamic>>[
          {'kind': 'file', 'name': 'b.jpg', 'bytes': 42},
          {'kind': 'file', 'name': 'a.PNG', 'bytes': 42},
        ],
      };
    }
    if (op['after'] == null) {
      return {
        'entries': <Map<String, dynamic>>[
          {'kind': 'dir', 'name': 'album'},
          {'kind': 'dir', 'name': '..'},
          {'kind': 'file', 'name': 'notes.txt'},
        ],
        'next': 'notes.txt',
      };
    }
    return {
      'entries': <Map<String, dynamic>>[
        {'kind': 'file', 'name': rootImage, 'bytes': 42},
        {'kind': 'file', 'name': '../bad.png', 'bytes': 42},
        {'kind': 'link', 'name': 'link.jpg'},
      ],
    };
  }
}

Future<_GalleryApi> _openServerGallery(
  WidgetTester tester, {
  required bool desktop,
  _GalleryApi? other,
}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  const profile = ServerProfile(
    id: 'test',
    name: '测试服务器',
    origin: 'http://localhost',
    rememberSecret: true,
  );
  const second = ServerProfile(
    id: 'other',
    name: '备用服务器',
    origin: 'http://127.0.0.1:9091',
    rememberSecret: true,
  );
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([
      profile.toJson(),
      if (other != null) second.toJson(),
    ]),
    'ui.dockApps': <String>['music', 'remote-desktop'],
    'ui.desktop': desktop,
  });
  FlutterSecureStorage.setMockInitialValues({
    'server-key-test': 'test',
    if (other != null) 'server-key-other': 'other',
  });
  final api = _GalleryApi();
  await tester.pumpWidget(
    XingxunDesktopApp(
      createApi: (server, _) => server.id == profile.id ? api : other!,
    ),
  );
  await tester.pumpAndSettle();
  final entry = desktop
      ? find.byKey(const Key('dock-image-viewer'))
      : find.text('图片浏览');
  if (desktop) {
    final icon = find.descendant(of: entry, matching: find.byType(IconButton));
    expect(tester.widget<IconButton>(icon).onPressed, isNull);
    await openServersFromDesktop(tester);
  } else {
    final button = find.ancestor(
      of: entry,
      matching: find.byWidgetPredicate((w) => w is TextButton),
    );
    expect(tester.widget<TextButton>(button).onPressed, isNull);
  }
  await tester.tap(find.text(profile.name).hitTestable());
  await tester.pumpAndSettle();
  expect(api.pages, isEmpty);
  await tester.tap(entry);
  await settle(tester);
  final viewer = tester.widget<ServerGalleryPanel>(
    find.byType(ServerGalleryPanel),
  );
  expect(viewer.api, same(api));
  expect(viewer.serverName, profile.name);
  expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
  for (final label in ['打开文件夹', '打开图片']) {
    expect(find.text(label), findsNothing);
    expect(find.byTooltip(label), findsNothing);
  }
  return api;
}

Future<void> _enterAlbum(WidgetTester tester, _GalleryApi api) async {
  await tester.pumpWidget(
    MaterialApp(
      home: ServerGalleryPanel(api: api, serverName: '测试服务器'),
    ),
  );
  await settle(tester);
  await tester.tap(find.byKey(const Key('gallery-folder-album')));
  await tester.pump();
}

final bytes = File('assets/app_icon.png').readAsBytesSync();

List<GalleryImage> album(int count, [Future<Uint8List> Function(int)? read]) =>
    List.generate(
      count,
      (i) => GalleryImage(
        name: 'photo-$i.png',
        path: '/photos/photo-$i.png',
        read: () async => read == null ? bytes : await read(i),
      ),
    );

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  // 图片解码在引擎线程上完成，虚拟时钟不能推进这部分工作。
  for (
    var i = 0;
    i < 50 && find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  expect(find.byType(CircularProgressIndicator), findsNothing);
  await tester.pumpAndSettle();
}

Future<void> key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await settle(tester);
}

void main() {
  testWidgets('连接后从 Dock 分页浏览服务器图片，切换目录后最小化再恢复', (tester) async {
    final api = await _openServerGallery(tester, desktop: true);
    expect(api.pages.map((p) => p['path']), ['.', '.']);
    expect(api.pages.map((p) => p['after']), [null, 'notes.txt']);
    expect(api.pages.map((p) => p['hide_hidden']), everyElement(true));
    final panel = find.byType(ImageBrowserPanel);
    Iterable<String> names() => tester
        .widget<ImageBrowserPanel>(panel)
        .initialImages
        .map((image) => image.name);
    expect(names(), ['cover.jpg']);
    expect(api.downloads, ['cover.jpg']);
    expect(find.byKey(const Key('gallery-folder-..')), findsNothing);
    await tester.tap(find.byKey(const Key('gallery-folder-album')));
    await settle(tester);
    expect(api.pages.last['path'], 'album');
    expect(api.pages.last['after'], isNull);
    expect(names(), ['a.PNG', 'b.jpg']);
    expect(api.downloads, containsAll(['album/a.PNG', 'album/b.jpg']));

    final state = tester.state(panel);
    await tester.tap(find.byTooltip('最小化').hitTestable().last);
    await settle(tester);
    expect(panel, findsNothing);
    await tester.tap(find.byKey(const Key('dock-image-viewer')));
    await settle(tester);
    expect(tester.state(panel), same(state));
    await tester.tap(find.byTooltip('上一级').hitTestable());
    await settle(tester);
    expect(api.pages.last['path'], '.');
    expect(names(), ['cover.jpg']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('切换服务器后关闭旧图库，新窗口从新服务器的工作目录开始', (tester) async {
    final other = _GalleryApi()..rootImage = 'new.png';
    final first = await _openServerGallery(tester, desktop: true, other: other);
    await tester.tap(find.byKey(const Key('gallery-folder-album')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('dock-servers')));
    await settle(tester);
    await tester.tap(find.text('备用服务器').hitTestable());
    await settle(tester);
    expect(find.byType(ServerGalleryPanel, skipOffstage: false), findsNothing);
    await tester.tap(find.byKey(const Key('dock-image-viewer')));
    await settle(tester);
    final viewer = tester.widget<ServerGalleryPanel>(
      find.byType(ServerGalleryPanel),
    );
    expect(viewer.api, same(other));
    expect(viewer.serverName, '备用服务器');
    expect(other.pages.map((p) => p['path']), ['.', '.']);
    expect(other.downloads, ['new.png']);
    expect(first.pages.map((p) => p['path']), ['.', '.', 'album']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('连接后从侧栏打开服务器图库，刷新后查看更新的大图', (tester) async {
    final api = await _openServerGallery(tester, desktop: false);
    expect(api.downloads, ['cover.jpg']);
    api.rootImage = 'changed.webp';
    await tester.tap(find.byTooltip('刷新').hitTestable());
    await settle(tester);
    expect(api.pages.map((p) => p['after']), [
      null,
      'notes.txt',
      null,
      'notes.txt',
    ]);
    expect(api.downloads.last, 'changed.webp');
    await tester.tap(find.byTooltip('大图'));
    await settle(tester);
    expect(find.text('changed.webp'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄窗口打开空目录时清空旧图，切换隐藏项重新读取当前目录', (tester) async {
    tester.view.physicalSize = const Size(440, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _GalleryApi()..onAlbum = () => {'entries': []};
    await _enterAlbum(tester, api);
    await settle(tester);
    expect(find.text('此目录没有图片'), findsOneWidget);
    expect(find.byType(ImageBrowserPanel), findsNothing);
    expect(api.pages.last['hide_hidden'], isTrue);
    api.onAlbum = () => {
      'entries': [
        {'kind': 'file', 'name': '.hidden.png', 'bytes': 42},
      ],
    };
    await tester.tap(find.byTooltip('显示隐藏项'));
    await settle(tester);
    expect(api.pages.last['hide_hidden'], isFalse);
    expect(api.pages.last['path'], 'album');
    expect(api.downloads.last, 'album/.hidden.png');
    expect(find.text('此目录没有图片'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('服务器目录加载失败后原地重试', (tester) async {
    final api = _GalleryApi()..onAlbum = () => throw StateError('连接中断');
    await _enterAlbum(tester, api);
    await settle(tester);
    expect(find.text('无法读取服务器目录'), findsOneWidget);
    expect(find.text('连接中断'), findsOneWidget);
    expect(find.byType(ImageBrowserPanel), findsNothing);
    api.onAlbum = null;
    await tester.tap(find.text('重试'));
    await settle(tester);
    expect(api.pages.map((p) => p['path']), ['.', '.', 'album', 'album']);
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    expect(find.text('无法读取服务器目录'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('加载期间返回工作目录，迟到的子目录响应不会覆盖新内容', (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    final api = _GalleryApi()..onAlbum = () => pending.future;
    await _enterAlbum(tester, api);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.text('工作目录'));
    await settle(tester);
    final panel = find.byType(ImageBrowserPanel);
    final root = tester.state(panel);
    pending.complete({
      'entries': [
        {'kind': 'file', 'name': 'late.png', 'bytes': 42},
      ],
      'next': 'late.png',
    });
    await settle(tester);
    expect(api.pages.map((p) => p['path']), ['.', '.', 'album', '.', '.']);
    expect(tester.state(panel), same(root));
    expect(api.downloads, ['cover.jpg', 'cover.jpg']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('切换播放间隔后按新的时长自动翻页', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: ImageBrowserPanel(initialImages: album(2))),
    );
    await settle(tester);
    await tester.tap(find.byTooltip('大图'));
    await settle(tester);
    expect(find.text('photo-0.png'), findsOneWidget);
    await tester.tap(find.byTooltip('播放幻灯片'));
    await settle(tester);
    await tester.tap(find.byTooltip('播放间隔'));
    await settle(tester);
    await tester.tapAt(tester.getCenter(find.text('5 秒')));
    await settle(tester);
    expect(find.text('5 秒'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    expect(find.text('2 / 2'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.text('photo-1.png'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('双击缩略图进入大图，切换后复位缩放，返回网格保留选中项', (tester) async {
    final reads = <int>[];
    final images = album(5, (i) async {
      reads.add(i);
      return bytes;
    });
    await tester.pumpWidget(
      MaterialApp(home: ImageBrowserPanel(initialImages: images)),
    );
    await settle(tester);
    final target = find.byKey(const Key('gallery-tile-3'));
    await tester.tap(target);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(target);
    await settle(tester);
    expect(find.byKey(const Key('gallery-strip')), findsOneWidget);
    expect(find.text('4 / 5'), findsOneWidget);
    final transform = tester
        .widget<InteractiveViewer>(find.byType(InteractiveViewer))
        .transformationController!;
    await tester.tap(find.byTooltip('放大'));
    await settle(tester);
    expect(transform.value.getMaxScaleOnAxis(), greaterThan(1));
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(transform.value.getMaxScaleOnAxis(), 1);
    expect(find.text('5 / 5'), findsOneWidget);
    await tester.tap(find.byTooltip('下一张'));
    await settle(tester);
    expect(find.text('1 / 5'), findsOneWidget);
    await tester.tap(find.byKey(const Key('gallery-tile-1')));
    await settle(tester);
    await tester.tap(find.byTooltip('缩略图'));
    await settle(tester);
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    expect(find.text('2 / 5'), findsOneWidget);
    expect(reads, unorderedEquals([0, 1, 2, 3, 4]));
    await key(tester, LogicalKeyboardKey.enter);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('幻灯片到末尾循环，空格暂停，Esc 退出时回到原窗口对应图片', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    openGalleryWindow(
      tester.element(find.byType(Scaffold)),
      images: album(3),
      initialIndex: 2,
    );
    await settle(tester);
    await tester.tap(find.byTooltip('播放幻灯片'));
    await settle(tester);
    expect(find.byKey(const Key('gallery-slideshow')), findsOneWidget);
    expect(find.byType(FileImageWindow), findsNothing);
    expect(find.text('3 / 3'), findsOneWidget);
    await tester.tap(find.byTooltip('暂停播放'));
    await settle(tester);
    expect(find.byTooltip('继续播放'), findsOneWidget);
    await tester.tap(find.byTooltip('继续播放'));
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(find.text('1 / 3'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.space);
    expect(find.byTooltip('继续播放'), findsOneWidget);
    await tester.pump(const Duration(seconds: 9));
    expect(find.text('1 / 3'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.arrowRight);
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.byKey(const Key('gallery-slideshow')), findsNothing);
    expect(find.text('/photos/photo-1.png'), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    expect(find.byType(FileImageWindow), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('远程图加载完才开始计时，损坏图片可跳过，退出后停止播放', (tester) async {
    final pending = Completer<Uint8List>();
    final images = album(
      2,
      (i) async => i == 0 ? pending.future : throw StateError('读取失败'),
    );
    await tester.pumpWidget(
      MaterialApp(home: ImageBrowserPanel(initialImages: images)),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    await tester.pump(const Duration(seconds: 12));
    expect(find.byKey(const Key('gallery-slideshow')), findsOneWidget);
    expect(find.text('1 / 2'), findsOneWidget);
    pending.complete(bytes);
    await settle(tester);
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(find.text('读取失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
    expect(find.text('1 / 2'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄窗口打开靠后的图片，胶片带和网格滚动到选中项，仅读取邻近图片', (tester) async {
    tester.view.physicalSize = const Size(440, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final reads = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: FileImageWindow.gallery(
          images: album(500, (i) async {
            reads.add(i);
            return bytes;
          }),
          initialIndex: 461,
          startInGrid: false,
        ),
      ),
    );
    await settle(tester);
    final selected = find.byKey(const Key('gallery-tile-461'));
    expect(selected.hitTestable(), findsOneWidget);
    expect(reads.first, 461);
    expect(reads.length, lessThan(20));
    await tester.tap(find.byTooltip('缩略图'));
    await settle(tester);
    expect(selected.hitTestable(), findsOneWidget);
    expect(reads.length, lessThan(40));
    await tester.pumpWidget(const SizedBox());
  });
}
