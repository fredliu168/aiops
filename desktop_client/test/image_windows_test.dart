import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('图片可多开、拖动移动、调整大小并独立关闭', (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=',
    );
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
    final frame = find
        .descendant(of: second, matching: find.byType(ClipRRect))
        .first;
    final title = find.descendant(
      of: second,
      matching: find.byKey(const ValueKey('file-window-title')),
    );
    final initial = tester.getRect(frame);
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
