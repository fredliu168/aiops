import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('控制中心合并应用画面和帧率并提供全屏和退出控制', (t) async {
    final updates = <MacDesktopSettings>[];
    var full = false;
    var exits = 0;
    var reject = true;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, refresh) => Align(
              alignment: Alignment.topRight,
              child: DesktopControls(
                settings: updates.lastOrNull ?? const MacDesktopSettings(),
                fullscreen: full,
                onToggle: () => refresh(() => full = !full),
                onExit: () => exits++,
                onApply: (s) async {
                  if (reject) throw StateError('切换失败');
                  refresh(() => updates.add(s));
                },
              ),
            ),
          ),
        ),
      ),
    );
    Future<void> tap(Finder f) async {
      await t.tap(f);
      await t.pumpAndSettle();
    }

    final button = find.text('控制中心');
    await tap(button);
    expect(
      t.widget<FilledButton>(find.widgetWithText(FilledButton, '应用')).onPressed,
      isNull,
    );
    await tap(find.byKey(const Key('desktop-resolution')));
    await tap(find.text('1920 × 1080').last);
    await tap(find.byKey(const Key('desktop-framerate')));
    await tap(find.text('90 FPS').last);
    await tap(find.byKey(const Key('desktop-framerate')));
    await tap(find.text('144 FPS').last);
    expect(updates, isEmpty);
    await tap(find.text('应用'));
    expect(find.text('切换失败'), findsOneWidget);
    expect(updates, isEmpty);
    reject = false;
    await tap(find.text('应用'));
    expect(updates, [
      const MacDesktopSettings(width: 1920, height: 1080, fps: 144),
    ]);
    await tap(button);
    await tap(find.text('进入全屏'));
    expect(full, isTrue);
    await tap(button);
    await tap(find.text('退出全屏'));
    expect(full, isFalse);
    await tap(button);
    await tap(find.text('退出控制'));
    expect(exits, 1);
  });
}
