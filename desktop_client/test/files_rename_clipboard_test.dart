import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_rename_test.dart' show RenameApi, clickTwice, openFiles;

Future<void> _shortcut(WidgetTester tester, LogicalKeyboardKey key) async {
  final modifier = defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

List<String> _trackClipboard(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final writes = <String>[];
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') writes.add(call.arguments['text']);
    if (call.method == 'Clipboard.getData') return {'text': '新名称'};
    return null;
  });
  final read = readClipboardPaths;
  var fileReads = 0;
  readClipboardPaths = () async {
    fileReads++;
    return [];
  };
  addTearDown(() {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    readClipboardPaths = read;
    expect(fileReads, 0);
  });
  return writes;
}

void main() {
  final platforms = TargetPlatformVariant({
    TargetPlatform.windows,
    TargetPlatform.macOS,
  });
  final field = find.byKey(const ValueKey('file-rename-input'));

  for (final grid in [false, true]) {
    testWidgets('${grid ? "图标" : "列表"}重命名时复制、剪切和粘贴只操作文字', (tester) async {
      final api = RenameApi();
      await openFiles(tester, api);
      if (grid) {
        await tester.tap(find.byTooltip('图标视图'));
        await tester.pumpAndSettle();
      }
      await clickTwice(tester, 'readme.txt');
      await tester.pumpAndSettle();
      final writes = _trackClipboard(tester);
      final controller = tester.widget<TextField>(field).controller!;
      await _shortcut(tester, LogicalKeyboardKey.keyC);
      expect(writes, ['readme']);
      await tester.enterText(field, '照片 IMG_0123.HEIC');
      controller.selection = const TextSelection(
        baseOffset: 3,
        extentOffset: 0,
      );
      await tester.pump();
      await _shortcut(tester, LogicalKeyboardKey.keyC);
      await _shortcut(tester, LogicalKeyboardKey.keyX);
      expect(controller.text, 'IMG_0123.HEIC');
      await _shortcut(tester, LogicalKeyboardKey.keyA);
      await _shortcut(tester, LogicalKeyboardKey.keyC);
      expect(writes, ['readme', '照片 ', '照片 ', 'IMG_0123.HEIC']);
      await _shortcut(tester, LogicalKeyboardKey.keyV);
      expect(controller.text, '新名称');
      expect(field, findsOneWidget);
      expect(
        api.calls.where((op) => op['op'] == 'transfer' || op['op'] == 'rename'),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox());
    }, variant: platforms);
  }

  testWidgets('重命名后直接右键能复制默认选中的文件名', (tester) async {
    await openFiles(tester, RenameApi());
    await clickTwice(tester, 'readme.txt');
    await tester.pumpAndSettle();
    final writes = _trackClipboard(tester);
    final rightClick = await tester.startGesture(
      tester.getTopLeft(field) + const Offset(13, 13),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await tester.pump(const Duration(milliseconds: 180));
    await rightClick.up();
    await tester.pumpAndSettle();
    expect(find.text('下载'), findsNothing);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(writes, ['readme']);
    expect(field, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);

  testWidgets('从文件菜单打开重命名对话框后可以复制全名', (tester) async {
    await openFiles(tester, RenameApi());
    await tester.tap(
      find.text('readme.txt'),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsOneWidget);
    final writes = _trackClipboard(tester);
    await _shortcut(tester, LogicalKeyboardKey.keyA);
    await _shortcut(tester, LogicalKeyboardKey.keyC);
    expect(writes, ['readme.txt']);
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
