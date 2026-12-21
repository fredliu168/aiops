import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=',
  );

  testWidgets('桌面打开图片复用图片浏览，始终只有一个 Dock 图标，最小化恢复保留状态', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'ui.dockApps': <String>['music', 'remote-desktop'],
      'ui.desktop': true,
    });
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    final context = tester.element(
      find.byKey(const ValueKey('desktop-surface')),
    );
    final dock = find.byKey(const ValueKey('dock-image-viewer'));
    final browser = find.byType(ImageBrowserPanel);
    final frame = find.byKey(const ValueKey('desktop-window-0'));
    Color? indicator() {
      final dot = tester.widget<Container>(
        find.byKey(const ValueKey('dock-indicator-image-viewer')),
      );
      return (dot.decoration as BoxDecoration).color;
    }

    for (final name in ['first.png', 'second.png']) {
      openImageFileWindow(
        name == 'first.png' ? context : tester.element(dock),
        name: name,
        path: '/$name',
        bytes: bytes,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(frame, findsOneWidget);
      expect(browser, findsOneWidget);
      expect(find.text(name), findsOneWidget);
      expect(frontDesktopSection.value, 'image-viewer');
      expect(find.byType(FileImageWindow, skipOffstage: false), findsNothing);
      expect(find.byTooltip(name), findsNothing);
      expect(
        find.image(const AssetImage('assets/macos-icons/image-viewer.png')),
        findsOneWidget,
      );
      expect(indicator(), Colors.white);
    }
    final state = tester.state(browser);
    final initial = tester.getRect(frame);
    await tester.tap(find.byTooltip('最小化'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));
    expect(tester.getRect(frame).width, inExclusiveRange(0, initial.width));
    await tester.pump(const Duration(milliseconds: 300));
    expect(browser, findsNothing);
    expect(indicator(), Colors.white);
    await tester.tap(dock);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.state(browser), same(state));
    expect(tester.getRect(frame), initial);
    expect(find.text('second.png'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(browser, findsNothing);
    expect(dock, findsOneWidget);
    expect(indicator(), Colors.transparent);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('没有 Dock 时图片浮窗可多开、拖动、调整大小并独立关闭', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final name in ['first.png', 'second.png'])
                  TextButton(
                    onPressed: () => openImageFileWindow(
                      context,
                      name: name,
                      path: '/$name',
                      bytes: bytes,
                    ),
                    child: Text(name),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('first.png'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('second.png').first);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(FileImageWindow), findsNWidgets(2));
    final second = find.byWidgetPredicate(
      (widget) => widget is FileImageWindow && widget.name == 'second.png',
    );
    final frame = find.descendant(
      of: second,
      matching: find.byKey(const ValueKey('file-window-frame')),
    );
    final title = find.descendant(
      of: second,
      matching: find.byKey(const ValueKey('file-window-title')),
    );
    final initial = tester.getRect(frame);
    expect(tester.getSize(title).height, 44);
    final caption = find.descendant(
      of: title,
      matching: find.text('second.png'),
    );
    expect(tester.getCenter(caption).dx, closeTo(initial.center.dx, 1));
    await tester.dragFrom(tester.getCenter(title), const Offset(-65, -45));
    await tester.pump(const Duration(milliseconds: 300));
    final moved = tester.getRect(frame);
    expect(moved.left, lessThan(initial.left));
    expect(moved.top, lessThan(initial.top));
    await tester.dragFrom(
      moved.bottomRight - const Offset(5, 5),
      const Offset(90, 65),
    );
    await tester.pump(const Duration(milliseconds: 300));
    final resized = tester.getRect(frame);
    expect(resized.width, greaterThan(moved.width));
    expect(resized.height, greaterThan(moved.height));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(FileImageWindow), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(FileImageWindow),
        matching: find.byTooltip('关闭'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(FileImageWindow), findsNothing);
    expect(find.text('first.png'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
