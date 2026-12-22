import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  testWidgets('滚轮和触控板各转发一次，使用缩放后的远端坐标和一致的方向', (t) async {
    final events = <(Offset, Offset)>[];
    await t.pumpWidget(
      Center(
        child: SizedBox(
          width: 400,
          height: 300,
          child: RemoteDesktopSurface(
            onScroll: (point, delta, _) => events.add((point, delta)),
            child: const SizedBox(width: 800, height: 600),
          ),
        ),
      ),
    );
    const point = Offset(320, 250);
    t.binding.handlePointerEvent(
      const PointerScrollEvent(position: point, scrollDelta: Offset(2, 30)),
    );
    final trackpad = await t.createGesture(kind: PointerDeviceKind.trackpad);
    await trackpad.panZoomStart(point);
    await trackpad.panZoomUpdate(point, pan: const Offset(-2, -30));
    await trackpad.panZoomEnd();
    expect(events, [
      (const Offset(240, 200), const Offset(2, 30)),
      (const Offset(240, 200), const Offset(2, 30)),
    ]);
  });

  testWidgets('仅在远程画面内隐藏本机光标，移出、遮挡和关闭时恢复', (t) async {
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    final tracker = RendererBinding.instance.mouseTracker;
    Future<void> move(Offset position, MouseCursor cursor) async {
      await mouse.moveTo(position);
      await t.pump();
      expect(tracker.debugDeviceActiveCursor(1), cursor);
    }

    await t.pumpWidget(
      const MaterialApp(
        home: Center(
          child: SizedBox(
            width: 600,
            height: 400,
            child: Stack(
              fit: StackFit.expand,
              children: [
                RemoteDesktopSurface(
                  child: SizedBox(width: 1920, height: 1080),
                ),
                Positioned(
                  top: 32,
                  left: 0,
                  right: 0,
                  height: 40,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: ColoredBox(color: Colors.blue),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await mouse.addPointer(location: Offset.zero);
    await move(const Offset(400, 300), SystemMouseCursors.none);
    await move(const Offset(400, 115), SystemMouseCursors.basic);
    await move(const Offset(400, 150), SystemMouseCursors.click);
    await move(const Offset(400, 320), SystemMouseCursors.none);
    await move(const Offset(730, 300), SystemMouseCursors.basic);
    await move(const Offset(400, 300), SystemMouseCursors.none);
    await t.pumpWidget(const SizedBox.expand());
    await t.pump();
    expect(tracker.debugDeviceActiveCursor(1), SystemMouseCursors.basic);
    await mouse.removePointer();
  });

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
