import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('点选分辨率或帧率立即重连，保留上次设置和全屏、退出功能', (t) async {
    final updates = <NativeDesktopSettings>[];
    var full = false;
    var exits = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (_, refresh) => Align(
              alignment: Alignment.topRight,
              child: DesktopControls(
                settings: updates.lastOrNull ?? const NativeDesktopSettings(),
                fullscreen: full,
                onToggle: () => refresh(() => full = !full),
                onExit: () => exits++,
                onApply: (s) async {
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
    expect(find.text('应用'), findsNothing);
    await tap(find.byKey(const Key('desktop-resolution')));
    await tap(find.text('1920 × 1080').last);
    expect(updates, [const NativeDesktopSettings(width: 1920, height: 1080)]);
    await tap(find.byKey(const Key('desktop-framerate')));
    await tap(find.text('90 FPS').last);
    expect(
      updates.last,
      const NativeDesktopSettings(width: 1920, height: 1080, fps: 90),
    );
    await tap(find.byKey(const Key('desktop-framerate')));
    await tap(find.text('90 FPS').last);
    expect(updates, hasLength(2));
    await tap(find.byKey(const Key('desktop-resolution')));
    await tap(find.text('1280 × 720').last);
    expect(
      updates.last,
      const NativeDesktopSettings(width: 1280, height: 720, fps: 90),
    );
    await tap(find.text('进入全屏'));
    expect(full, isTrue);
    await tap(button);
    await tap(find.text('退出全屏'));
    expect(full, isFalse);
    await tap(button);
    await tap(find.text('退出控制'));
    expect(exits, 1);
  });

  testWidgets('重连时禁止重复设置，失败恢复已生效的值并可重试', (t) async {
    final attempts = <NativeDesktopSettings>[];
    final first = Completer<void>();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: DesktopControls(
              settings: const NativeDesktopSettings(),
              fullscreen: false,
              onApply: (next) {
                attempts.add(next);
                return attempts.length == 1 ? first.future : Future.value();
              },
              onToggle: () {},
              onExit: () {},
            ),
          ),
        ),
      ),
    );
    Future<void> tap(String label) async {
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }

    const expected = NativeDesktopSettings(fps: 144);
    await tap('控制中心');
    await tap('帧率');
    await tap('144 FPS');
    expect(attempts, [expected]);
    expect(find.text('正在重新连接…'), findsOneWidget);
    await tap('分辨率');
    expect(find.text('1280 × 720'), findsNothing);
    expect(attempts, [expected]);
    first.completeError(StateError('切换失败'));
    await t.pumpAndSettle();
    expect(find.text('切换失败'), findsOneWidget);
    expect(find.text('8 FPS'), findsOneWidget);
    await tap('重试');
    expect(attempts, [expected, expected]);
    expect(find.text('144 FPS'), findsOneWidget);
    expect(find.text('重试'), findsNothing);
    expect(find.text('切换失败'), findsNothing);
  });
  testWidgets('悬停展开左侧菜单，窄窗口可返回和传输文件', (t) async {
    bool? upload;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: DesktopControls(
              settings: const NativeDesktopSettings(),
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
