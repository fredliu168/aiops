import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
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
    expect(saved, '${target.path}/wallpaper.jpg');
    expect(File(saved).readAsBytesSync(), [1, 2, 3]);

    // 不认识的扩展名回退成 png。
    final odd = File('${source.path}/note.xyz')..writeAsStringSync('x');
    expect(await importWallpaper(odd, target), '${target.path}/wallpaper.png');

    // 目标目录不存在时自动创建。
    final nested = '${target.path}/deeper/assets';
    final again = await importWallpaper(image, Directory(nested));
    expect(File(again).existsSync(), isTrue);
  });

  testWidgets('设置了自定义壁纸就显示图片文件，否则用内置照片', (tester) async {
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
    expect(find.byType(Image), findsWidgets, reason: '默认用内置照片');

    await pumpWith(png.path);
    expect(find.byKey(const ValueKey('custom-wallpaper')), findsOneWidget);
    final image = tester.widget<Image>(
      find.byKey(const ValueKey('custom-wallpaper')),
    );
    expect(image.image, isA<FileImage>());

    // 路径失效时回退到内置照片，不崩。
    await pumpWith('${dir.path}/missing.png');
    expect(find.byKey(const ValueKey('custom-wallpaper')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
