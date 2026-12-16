import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  for (final (platform, modifier) in [
    (TargetPlatform.macOS, LogicalKeyboardKey.metaLeft),
    (TargetPlatform.macOS, LogicalKeyboardKey.controlLeft),
    (TargetPlatform.windows, LogicalKeyboardKey.controlLeft),
  ]) {
    testWidgets(
      '${platform.name} 可用 ${modifier.keyLabel}+V 粘贴完整 URL 和密钥并替换选区',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(1440, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SharedPreferences.setMockInitialValues({'ui.desktop': false});
        FlutterSecureStorage.setMockInitialValues({});
        var clipboard = '';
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

        final address = fields.at(1), secret = fields.at(2);
        final url = 'https://example.com:9100/${'a' * 64}';
        await paste(address, url);
        final controller = tester.widget<TextField>(address).controller!;
        expect(controller.text, url);
        controller.selection = TextSelection(
          baseOffset: url.indexOf('9100'),
          extentOffset: url.indexOf('9100') + 4,
        );
        await paste(address, '8443');
        expect(controller.text, url.replaceFirst('9100', '8443'));
        final key = List.filled(64, 'a').join();
        await paste(secret, key);
        expect(tester.widget<TextField>(secret).controller!.text, key);
        expect(tester.widget<TextField>(secret).obscureText, isTrue);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );
  }
}
