import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('top edge reveals controls without resizing the desktop', (
    t,
  ) async {
    const frame = Key('frame');
    await t.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 500,
            height: 320,
            child: DesktopViewport(
              toolbar: (full, toggle) => TextButton(
                onPressed: toggle,
                child: Text(full ? 'exit' : 'enter'),
              ),
              child: const SizedBox.expand(key: frame),
            ),
          ),
        ),
      ),
    );
    final window = t.getRect(find.byKey(frame));
    expect(window.width, 500);
    await t.tap(find.text('enter'));
    await t.pumpAndSettle();
    expect(find.text('exit'), findsNothing);
    final bounds = t.getRect(find.byKey(frame));
    expect(bounds, const Rect.fromLTWH(0, 0, 800, 600));
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: bounds.center);
    await mouse.moveTo(const Offset(400, 4));
    await t.pumpAndSettle();
    expect(find.text('exit'), findsOneWidget);
    expect(t.getRect(find.byKey(frame)), bounds);
    await mouse.moveTo(bounds.center);
    await t.pumpAndSettle();
    expect(find.text('exit'), findsNothing);
    await mouse.moveTo(const Offset(400, 4));
    await t.pumpAndSettle();
    await t.tap(find.text('exit'));
    await t.pumpAndSettle();
    expect(find.text('enter'), findsOneWidget);
    expect(t.getRect(find.byKey(frame)), window);
    await mouse.removePointer();
  });
}
