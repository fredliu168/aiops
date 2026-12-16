import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_svg/flutter_svg.dart' show SvgPicture;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  test('importWallpaper 把图片拷进容器目录并保留扩展名', () async {
    final source = Directory.systemTemp.createTempSync('wallpaper-src-');
    final target = Directory.systemTemp.createTempSync('wallpaper-dst-');
    addTearDown(() {
      source.deleteSync(recursive: true);
      target.deleteSync(recursive: true);
    });
    final image = File('${source.path}/photo.JPG')
      ..writeAsBytesSync(Uint8List.fromList([1, 2, 3]));

    final saved = await importWallpaper(image, target);
    expect(File(saved).uri, target.uri.resolve('wallpaper.jpg'));
    expect(File(saved).readAsBytesSync(), [1, 2, 3]);

    // 不认识的扩展名回退成 png。
    final odd = File('${source.path}/note.xyz')..writeAsStringSync('x');
    expect(
      File(await importWallpaper(odd, target)).uri,
      target.uri.resolve('wallpaper.png'),
    );

    // 目标目录不存在时自动创建。
    final nested = '${target.path}/deeper/assets';
    final again = await importWallpaper(image, Directory(nested));
    expect(File(again).existsSync(), isTrue);
  });

  test('连续导入 BMP 会切换缓存路径，并保留当前壁纸和原始文件', () async {
    final dir = Directory.systemTemp.createTempSync('wallpaper-bmp-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final target = Directory.fromUri(dir.uri.resolve('星巡 AI/'));
    final first = File.fromUri(dir.uri.resolve('第一张.BMP'))
      ..writeAsStringSync('a');
    final next = File.fromUri(dir.uri.resolve('第二张.bmp'))
      ..writeAsStringSync('b');

    final a = await importWallpaper(first, target);
    expect(a, endsWith('wallpaper.bmp'));
    // 旧版 Windows 将文件名用正斜杠拼在本机目录之后。
    final b = await importWallpaper(
      next,
      target,
      currentPath: a.replaceAll(r'\', '/'),
    );
    expect(b, isNot(a));
    expect(File(a).readAsStringSync(), 'a');
    expect(File(b).readAsStringSync(), 'b');
    expect(await importWallpaper(File(b), target, currentPath: a), b);
    expect(await importWallpaper(next, target, currentPath: b), a);
    expect(File(a).readAsStringSync(), 'b');
    expect(first.readAsStringSync(), 'a');
    expect(next.readAsStringSync(), 'b');
  });

  testWidgets('显示自定义壁纸或内置壁纸，路径失效时回退到默认 SVG', (tester) async {
    final dir = Directory.systemTemp.createTempSync('wallpaper-ui-');
    addTearDown(() => dir.deleteSync(recursive: true));
    // 1x1 透明 PNG。
    final png = File('${dir.path}/wall.png')
      ..writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
          'YPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
        ),
      );

    Future<void> pumpWith(String? path) async {
      await tester.pumpWidget(
        MaterialApp(home: DesktopWallpaperForTest(path: path)),
      );
      await tester.pump();
    }

    await pumpWith(null);
    expect(find.byKey(const ValueKey('custom-wallpaper')), findsNothing);
    expect(find.byType(SvgPicture), findsOneWidget);

    await pumpWith('golden');
    expect(find.byType(Image), findsOneWidget);
    await pumpWith('neopanic');
    expect(find.byType(SvgPicture), findsOneWidget);

    await pumpWith(png.path);
    expect(find.byKey(const ValueKey('custom-wallpaper')), findsOneWidget);
    final image = tester.widget<Image>(
      find.byKey(const ValueKey('custom-wallpaper')),
    );
    expect(image.image, isA<FileImage>());

    // 路径失效时回退到内置 SVG。
    await pumpWith('${dir.path}/missing.png');
    expect(find.byKey(const ValueKey('custom-wallpaper')), findsNothing);
    expect(find.byType(SvgPicture), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
