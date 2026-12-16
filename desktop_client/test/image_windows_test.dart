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

  testWidgets('桌面图片窗口能单独最小化，Dock 恢复时保留原有状态', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({'ui.desktop': true});
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    final context = tester.element(
      find.byKey(const ValueKey('desktop-surface')),
    );
    for (final name in ['first.png', 'second.png']) {
      openImageFileWindow(context, name: name, path: '/$name', bytes: bytes);
      await tester.pump(const Duration(milliseconds: 300));
    }
    final second = find.byWidgetPredicate(
      (w) => w is FileImageWindow && w.name == 'second.png',
    );
    final dots = find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> &&
          key.value.startsWith('dock-editor-indicator-');
    });
    void expectWhiteDots(int count) {
      expect(dots, findsNWidgets(count));
      for (final dot in tester.widgetList<Container>(dots)) {
        expect((dot.decoration as BoxDecoration).color, Colors.white);
      }
    }

    expectWhiteDots(2);
    final state = tester.state(second);
    final frame = find.descendant(
      of: second,
      matching: find.byKey(const ValueKey('file-window-frame')),
    );
    final initial = tester.getRect(frame);
    await tester.tap(
      find.descendant(of: second, matching: find.byTooltip('最小化')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));
    expect(tester.getRect(frame).width, inExclusiveRange(0, initial.width));
    await tester.pump(const Duration(milliseconds: 300));
    expect(second, findsNothing);
    expectWhiteDots(2);
    expect(find.byType(FileImageWindow), findsOneWidget);
    await tester.tap(find.byTooltip('second.png'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.state(second), same(state));
    expect(tester.getRect(frame), initial);
    expect(find.byType(FileImageWindow), findsNWidgets(2));
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      expectWhiteDots(1 - i);
    }
    expect(find.byType(FileImageWindow), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('图片可多开、拖动移动、调整大小并独立关闭', (tester) async {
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
