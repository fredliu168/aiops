import 'dart:async';
import 'dart:io';

import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

class _FolderPicker extends FilePickerPlatform {
  _FolderPicker(this.directory);
  final Directory directory;
  @override
  Future<Uri?> pickDirectory({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => directory.uri;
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
  test('选择文件夹只读取本层图片，按名称排列并限制大小', () async {
    final dir = Directory.systemTemp.createTempSync('image-browser');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/c.PNG').writeAsBytesSync(bytes);
    File('${dir.path}/B.jpg').writeAsBytesSync(bytes);
    File('${dir.path}/test.txt').writeAsStringSync('text');
    final large = File('${dir.path}/a.webp').openSync(mode: FileMode.write);
    large.truncateSync(galleryImageLimit + 1);
    large.closeSync();
    Directory('${dir.path}/folder.png').createSync();
    File('${dir.path}/folder.png/d.png').writeAsBytesSync(bytes);
    final photos = await galleryDirectory(dir);
    expect(photos.map((image) => image.name), ['a.webp', 'B.jpg', 'c.PNG']);
    expect(await photos[1].read(), bytes);
    await expectLater(photos.first.read(), throwsStateError);
  });

  testWidgets('离线时 Dock 可以打开图片浏览应用，支持最小化和恢复', (tester) async {
    tester.view.physicalSize = const Size(1240, 840);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'ui.desktop': true,
      'ui.dockOrder': ['files', 'servers'],
    });
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    final dock = find.byKey(const Key('dock-image-viewer'));
    await tester.tap(dock);
    await settle(tester);
    final panel = find.byType(ImageBrowserPanel);
    final state = tester.state(panel);
    expect(find.text('打开文件夹'), findsOneWidget);
    expect(find.text('打开图片'), findsOneWidget);
    await tester.tap(find.byTooltip('最小化'));
    await settle(tester);
    expect(panel, findsNothing);
    await tester.tap(dock);
    await settle(tester);
    expect(tester.state(panel), same(state));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('未连接服务器时也可从侧栏打开本机文件夹并调整播放间隔', (tester) async {
    final dir = Directory.systemTemp.createTempSync('photos');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/a.png').writeAsBytesSync(bytes);
    File('${dir.path}/b.png').writeAsBytesSync(bytes);
    final original = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _FolderPicker(dir);
    addTearDown(() => FilePickerPlatform.instance = original);
    SharedPreferences.setMockInitialValues({'ui.desktop': false});
    await tester.pumpWidget(const XingxunDesktopApp());
    await settle(tester);
    await tester.tap(find.text('图片浏览'));
    await settle(tester);
    await tester.runAsync(() async {
      await tester.tap(find.text('打开文件夹'));
    });
    for (
      var i = 0;
      i < 100 && find.byKey(const Key('gallery-grid')).evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    await settle(tester);
    expect(find.byKey(const Key('gallery-grid')), findsOneWidget);
    await tester.tap(find.byTooltip('大图'));
    await settle(tester);
    expect(find.text('a.png'), findsOneWidget);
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
    expect(find.text('b.png'), findsOneWidget);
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
