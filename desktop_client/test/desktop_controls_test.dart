import "dart:ui" show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('控制中心可以主动粘贴本机文字', (tester) async {
    var pastes = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DesktopControls(
            settings: const NativeDesktopSettings(),
            onApply: (_) async {},
            onPaste: () => pastes++,
            fullscreen: false,
            onToggle: () {},
            onExit: () {},
          ),
        ),
      ),
    );
    await tester.tap(find.text('控制中心'));
    await tester.pumpAndSettle();
    expect(pastes, 0);
    await tester.tap(find.text('粘贴本机文字'));
    await tester.pumpAndSettle();
    expect(pastes, 1);
  });

  testWidgets('远控标题栏按实际间隔显示上下行，窄窗分行，空闲归零', (t) async {
    var now = Duration.zero;
    final traffic = DesktopTraffic(clock: () => now);
    addTearDown(traffic.dispose);
    Future<void> show({bool compact = false}) => t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: DesktopNetworkSpeed(
              traffic,
              compact: compact,
              onDark: !compact,
            ),
          ),
        ),
      ),
    );
    await show();
    expect(find.text('0 B/s'), findsNWidgets(2));
    traffic.record(received: 1024 * 1024);
    traffic.record(received: 2 * 1024 * 1024, sent: 3072);
    // A busy event loop can delay the timer beyond its nominal second.
    now = const Duration(milliseconds: 1500);
    await t.pump(const Duration(seconds: 1));
    final down = find.text('2.0 MB/s');
    final up = find.text('2.0 KB/s');
    expect(t.getCenter(down).dx, lessThan(t.getCenter(up).dx));
    expect(find.byTooltip('远程桌面 · 下载 2.0 MB/s · 上传 2.0 KB/s'), findsOneWidget);
    await show(compact: true);
    expect(t.getCenter(down).dy, lessThan(t.getCenter(up).dy));
    expect(t.getSize(find.byType(DesktopNetworkSpeed)).height, lessThan(44));
    now += const Duration(seconds: 1);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('0 B/s'), findsNWidgets(2));
  });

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
  testWidgets('悬停展开左侧菜单，窄窗口可返回和传输文件', (t) async {
    bool? upload;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: DesktopControls(
              settings: const MacDesktopSettings(),
              fullscreen: false,
              onApply: (_) async {},
              onToggle: () {},
              onExit: () {},
              onFiles: (value) => upload = value,
            ),
          ),
        ),
      ),
    );
    Future<void> tap(String label) async {
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }

    await tap('控制中心');
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(t.getCenter(find.text('分辨率')));
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.check), findsOneWidget);
    final entry = find.text('1280 × 720').last;
    expect(t.getCenter(entry).dx, lessThan(t.getCenter(find.text('分辨率')).dx));
    await mouse.moveTo(t.getCenter(entry));
    await t.pumpAndSettle();
    expect(entry, findsOneWidget);
    await mouse.removePointer();
    await t.tapAt(const Offset(10, 10));
    await t.pumpAndSettle();
    t.view.physicalSize = const Size(340, 320) * t.view.devicePixelRatio;
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpAndSettle();
    await tap('控制中心');
    await tap('帧率');
    await tap('返回');
    await tap('文件传输');
    await tap('复制远端文件到本机');
    expect(upload, false);
  });
}
