import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  for (final modifier in [
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.controlLeft,
  ]) {
    testWidgets('添加服务器可用 ${modifier.keyLabel}+V 粘贴 IP 和密钥并替换选区', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(1440, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({'ui.desktop': false});
      FlutterSecureStorage.setMockInitialValues({});
      var clipboard = '159.223.89.150';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') return {'text': clipboard};
          if (call.method == 'Clipboard.hasStrings') {
            return {'value': clipboard.isNotEmpty};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(const XingxunDesktopApp());
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加服务器'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(MacDialog),
        matching: find.byType(TextField),
      );
      Future<void> paste(Finder field, String text) async {
        clipboard = text;
        await tester.ensureVisible(field);
        final editable = tester.widget<EditableText>(
          find.descendant(of: field, matching: find.byType(EditableText)),
        );
        if (!editable.focusNode.hasFocus) await tester.tap(field);
        await tester.pump();
        await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();
      }

      final ip = fields.at(1), secret = fields.at(3);
      await paste(ip, '159.223.89.150');
      expect(tester.widget<TextField>(ip).controller!.text, '159.223.89.150');
      final controller = tester.widget<TextField>(ip).controller!;
      controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 3,
      );
      await paste(ip, '101');
      expect(controller.text, '101.223.89.150');
      final key = List.filled(64, 'a').join();
      await paste(secret, key);
      expect(tester.widget<TextField>(secret).controller!.text, key);
      expect(tester.widget<TextField>(secret).obscureText, isTrue);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }
}
