import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart' show CodeEditor;
import 'package:xingxun_desktop/main.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot, filesWindows;

class _ThumbnailApi extends CrossWindowApi {
  _ThumbnailApi(
    this.png, {
    this.mixed = false,
    this.homePreview = false,
    this.modern = false,
    this.large = false,
  });

  final List<int> png;
  final bool mixed, homePreview;
  final bool modern, large;
  final previews = <String>[];
  int nanoseconds = 1720000000000000001;
  String photo = 'photo.PNG';
  String? failure;
  final reads = <String>[];
  int modified = 1;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'homepreview') {
      final path = op['path'] as String;
      if (op['thumbnail'] == true) {
        previews.add(path);
        return {'data': base64Encode(png)};
      }
      reads.add(path);
      final data = path == 'notes.txt' ? utf8.encode('read-only content') : png;
      return {
        'data': base64Encode(data),
        'total': data.length,
        'version': 'v1',
      };
    }
    if (op['op'] == 'thumbnail') {
      previews.add(op['path'] as String);
      if (!modern) throw StateError('请求格式无效');
      if (failure != null) throw StateError(failure!);
      return {'data': base64Encode(png)};
    }
    if (op['op'] == 'transfer') {
      reads.add((op['file'] as Map)['path'] as String);
      throw StateError('不应下载原图');
    }
    if (op['op'] == 'read' || op['op'] == 'range') {
      final path = op['path'] as String;
      reads.add(path);
      return {
        'data': base64Encode(path == 'album/broken.jpg' ? [1, 2, 3] : png),
      };
    }
    if (op['op'] != 'home') return super.call(op, prefix: prefix);
    return {
      'workspace': 'work',
      'home_preview': homePreview,
      'home_label': '/data',
      'entries': <Map<String, dynamic>>[
        if (op['path'] == '.') ...[
          {'kind': 'dir', 'name': 'work'},
          {'kind': 'file', 'name': 'outside.png', 'bytes': png.length},
          if (homePreview) {'kind': 'file', 'name': 'notes.txt', 'bytes': 17},
        ] else if (op['path'] == 'work')
          {'kind': 'dir', 'name': 'album'}
        else ...[
          {
            'kind': 'file',
            'name': photo,
            'bytes': large ? 24 * 1024 * 1024 : png.length,
            'modified': modified,
            if (modern) 'modified_ns': nanoseconds,
          },
          if (mixed) ...[
            {'kind': 'file', 'name': 'broken.jpg', 'bytes': 3},
            {'kind': 'dir', 'name': 'folder.png'},
            {'kind': 'link', 'name': 'link.png', 'bytes': 14},
            {
              'kind': 'file',
              'name': 'large.png',
              'bytes': 16 * 1024 * 1024 + 1,
            },
            {'kind': 'file', 'name': 'notes.txt', 'bytes': 20},
            {'kind': 'file', 'name': '../bad.png', 'bytes': 20},
          ],
        ],
      ],
    };
  }
}

class _PendingImagesApi extends CrossWindowApi {
  final reads = <String>[];
  final resume = Completer<void>();

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'thumbnail') throw StateError('请求格式无效');
    if (op['op'] == 'home' && op['path'] == '.') {
      return {
        'workspace': '',
        'home_label': '/data',
        'entries': <Map<String, dynamic>>[
          {'kind': 'dir', 'name': 'beta'},
          for (int i = 0; i < 100; i++)
            {'kind': 'file', 'name': 'image$i.png', 'bytes': 12},
        ],
      };
    }
    if (op['op'] == 'home' && op['path'] == 'beta') {
      return {
        'workspace': '',
        'home_label': '/data',
        'entries': <Map<String, dynamic>>[
          {'kind': 'file', 'name': 'current.png', 'bytes': _png().length},
        ],
      };
    }
    if (op['op'] == 'read') {
      reads.add(op['path'] as String);
      if (op['path'] == 'beta/current.png') {
        return {'data': base64Encode(_png())};
      }
      await resume.future;
      throw StateError('连接中断');
    }
    return super.call(op, prefix: prefix);
  }
}

Finder _thumbnail(String name) => find.byKey(ValueKey('file-thumbnail-$name'));

// 文件系统和引擎解码在测试时钟之外运行。要等到图片真正显示，排除占位图。
Future<void> _expectDecoded(WidgetTester tester, String name) async {
  final image = _thumbnail(name);
  final raw = find.descendant(of: image, matching: find.byType(RawImage));
  final placeholder = find.descendant(of: image, matching: find.byType(Image));
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    if (raw.evaluate().isNotEmpty &&
        placeholder.evaluate().isEmpty &&
        tester.widget<RawImage>(raw).image != null) {
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  fail('未显示 $name 的缩略图');
}

List<int> _png() => File('assets/macos-icons/pdf.png').readAsBytesSync();

Future<void> _openAlbum(WidgetTester tester, _ThumbnailApi api) async {
  await boot(tester, api);
  expect(find.text('outside.png'), findsOneWidget);
  expect(_thumbnail('outside.png'), findsNothing);
  expect(api.reads, isEmpty);
  expect(api.previews, isEmpty);
  for (final name in ['work', 'album']) {
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(ListTile, name),
        matching: find.byTooltip('打开'),
      ),
    );
    await tester.pumpAndSettle();
  }
  if (api.failure == null) await _expectDecoded(tester, api.photo);
}

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
  });

  for (final name in ['outside.png', 'notes.txt']) {
    testWidgets('工作区外双击只读预览 $name', (tester) async {
      final api = _ThumbnailApi(_png(), homePreview: true);
      await boot(tester, api);
      await _expectDecoded(tester, 'outside.png');
      expect(api.previews, ['outside.png']);
      await tester.tap(find.text(name));
      await tester.pump(const Duration(milliseconds: 70));
      await tester.tap(find.text(name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(api.reads, [name]);
      if (name == 'notes.txt') {
        final editor = tester.widget<CodeEditor>(find.byType(CodeEditor));
        expect(editor.readOnly, isTrue);
        expect(editor.controller!.text, 'read-only content');
        expect(find.text('保存'), findsNothing);
      } else {
        expect(find.byKey(const Key('file-quick-look')), findsOneWidget);
      }
    });
  }

  testWidgets('远程缩略图在选择和切换视图时复用，刷新后读取变更的图片', (tester) async {
    final api = _ThumbnailApi(_png());
    await _openAlbum(tester, api);
    expect(api.reads, ['album/photo.PNG']);
    await tester.tap(_thumbnail('photo.PNG'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.byTooltip('图标视图'));
    await tester.pumpAndSettle();
    await _expectDecoded(tester, 'photo.PNG');
    expect(
      find.ancestor(
        of: _thumbnail('photo.PNG'),
        matching: find.byType(GridView),
      ),
      findsOneWidget,
    );
    expect(api.reads, ['album/photo.PNG']);
    api.modified++;
    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('刷新')),
    );
    await tester.pumpAndSettle();
    await _expectDecoded(tester, 'photo.PNG');
    expect(api.reads, ['album/photo.PNG', 'album/photo.PNG']);
    expect(api.previews, ['album/photo.PNG'], reason: '每个旧连接只需探测一次');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('新版仅取小图，列表、刷新和图库复用，同秒改写后重新读取', (tester) async {
    final api = _ThumbnailApi(_png(), modern: true, large: true);
    await _openAlbum(tester, api);
    expect(api.previews, ['album/photo.PNG']);
    final refresh = find.descendant(
      of: filesWindows(),
      matching: find.byTooltip('刷新'),
    );
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    await _expectDecoded(tester, 'photo.PNG');
    expect(api.previews, hasLength(1));
    api.nanoseconds++;
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    await _expectDecoded(tester, 'photo.PNG');
    expect(api.previews, hasLength(2));
    await tester.tap(find.byTooltip('浏览图片'));
    await tester.pumpAndSettle();
    final grid = find.byKey(const Key('gallery-grid'));
    expect(grid, findsOneWidget);
    final rendered = find.descendant(of: grid, matching: find.byType(RawImage));
    expect(
      tester.widgetList<RawImage>(rendered).any((i) => i.image != null),
      isTrue,
    );
    expect(api.previews, hasLength(2));
    expect(api.reads, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('HEIC 可进入图库和空格预览，格式回退不影响其他文件的服务端缩略图', (tester) async {
    // 使用已有图标验证读取路径，不依赖运行测试的机器是否安装 HEIF 解码器。
    final api = _ThumbnailApi(_png(), modern: true)
      ..photo = 'photo.HEIC'
      ..failure = '不支持的图片格式';
    await _openAlbum(tester, api);
    await _expectDecoded(tester, api.photo);
    expect(api.previews, ['album/photo.HEIC']);
    expect(api.reads, ['album/photo.HEIC']);
    expect(find.byTooltip('浏览图片'), findsOneWidget);
    await tester.tap(find.text(api.photo));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('file-quick-look')), findsOneWidget);
    expect(api.reads.last, 'album/photo.HEIC');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    api.reads.clear();
    api.failure = null;
    api.photo = 'next.jpg';
    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('刷新')),
    );
    await tester.pumpAndSettle();
    await _expectDecoded(tester, api.photo);
    expect(api.previews.last, 'album/next.jpg');
    expect(api.reads, isEmpty);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('HEIF 缩略图遵守权限和大小限制，普通格式失败不回退', (tester) async {
    final api = _ThumbnailApi(_png(), modern: true)
      ..photo = 'photo.HeIf'
      ..failure = '没有读取权限';
    await _openAlbum(tester, api);
    expect(api.previews, ['album/photo.HeIf']);
    expect(api.reads, isEmpty);
    expect(find.byTooltip('没有读取权限'), findsOneWidget);
    api.photo = 'photo.jpg';
    api.failure = '不支持的图片格式';
    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('刷新')),
    );
    await tester.pumpAndSettle();
    expect(api.previews.last, 'album/photo.jpg');
    expect(api.reads, isEmpty);
    await tester.pumpWidget(const SizedBox());
    final large = _ThumbnailApi(_png(), modern: true, large: true)
      ..photo = 'large.heif'
      ..failure = '不支持的图片格式';
    await _openAlbum(tester, large);
    expect(large.previews, ['album/large.heif']);
    expect(large.reads, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('服务端拒绝时不下载原图，刷新可重试失败的缩略图', (tester) async {
    final api = _ThumbnailApi(_png(), modern: true)..failure = '没有读取权限';
    await _openAlbum(tester, api);
    expect(api.previews, ['album/photo.PNG']);
    expect(api.reads, isEmpty);
    expect(find.byTooltip('没有读取权限'), findsOneWidget);
    api.failure = null;
    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('刷新')),
    );
    await tester.pumpAndSettle();
    await _expectDecoded(tester, 'photo.PNG');
    expect(api.previews, hasLength(2));
    expect(api.reads, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('损坏图片回退文件图标，跳过目录、链接、无效路径和超大图片', (tester) async {
    final api = _ThumbnailApi(_png(), mixed: true);
    await _openAlbum(tester, api);
    expect(api.reads, unorderedEquals(['album/photo.PNG', 'album/broken.jpg']));
    for (final name in [
      'folder.png',
      'link.png',
      'large.png',
      'notes.txt',
      '../bad.png',
    ]) {
      expect(find.widgetWithText(ListTile, name), findsOneWidget);
      expect(_thumbnail(name), findsNothing);
    }
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'broken.jpg'),
        matching: find.byWidgetPredicate(
          (w) =>
              w is Image &&
              w.image == const AssetImage('assets/macos-icons/image.png'),
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('快速滚动和切换目录时限制并发，丢弃未开始的图片请求', (tester) async {
    final api = _PendingImagesApi();
    await boot(tester, api);
    expect(api.reads, hasLength(2));
    // 鼠标拖动文件会触发拖出下载，直接滚动列表模拟快速翻页。
    final scrollable = Scrollable.of(tester.element(_thumbnail('image0.png')));
    scrollable.position.jumpTo(1500);
    await tester.pumpAndSettle();
    expect(_thumbnail('image0.png'), findsNothing);
    expect(api.reads, hasLength(4));
    await tester.tap(find.text('beta').first);
    await tester.pumpAndSettle();
    await _expectDecoded(tester, 'current.png');
    expect(api.reads.last, 'beta/current.png');
    api.resume.complete();
    await tester.pumpAndSettle();
    expect(api.reads, hasLength(5));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('读取无进展超时后释放并发名额，允许后续图片开始加载', (tester) async {
    final api = _PendingImagesApi();
    await boot(tester, api);
    expect(api.reads, hasLength(2));
    await tester.pump(const Duration(seconds: 21));
    await tester.pumpAndSettle();
    expect(api.reads, hasLength(4));
    await tester.pumpWidget(const SizedBox());
    api.resume.complete();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('本地面板展示图片缩略图并保留单击选中', (tester) async {
    final dir = Directory.systemTemp.createTempSync('local-thumbnails-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/image.png').writeAsBytesSync(_png());
    Directory('${dir.path}/folder.png').createSync();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LocalBrowserPanel(
            initialDirectory: dir.path,
            remoteCount: 0,
            onDirectoryChanged: (_) {},
            onUpload: (_) async {},
            onDownloadHere: (_) async {},
          ),
        ),
      ),
    );
    await _expectDecoded(tester, 'image.png');
    expect(_thumbnail('folder.png'), findsNothing);
    await tester.tap(_thumbnail('image.png'));
    await tester.pump();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
