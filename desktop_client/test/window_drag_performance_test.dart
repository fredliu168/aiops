import 'package:flutter/widgets.dart' as fw;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop_window_test.dart'
    show openDesktopWindow, tapFilesDock, filesWindow, filesWindowId;

void main() {
  testWidgets(
    'moving a window preserves panels and follows every pointer delta',
    (tester) async {
      await openDesktopWindow(tester);
      await tapFilesDock(tester);
      final title = find.descendant(
        of: filesWindow(),
        matching: find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('window-title-'),
        ),
      );
      final gesture = await tester.startGesture(tester.getCenter(title));
      await gesture.moveBy(const Offset(24, 12));
      await tester.pump(); // Activate the window and cross the drag threshold.
      final before = tester.getRect(filesWindow());
      final rebuilds = <String>[];
      final original = fw.debugOnRebuildDirtyWidget;
      fw.debugOnRebuildDirtyWidget = (element, builtOnce) {
        rebuilds.add(element.widget.runtimeType.toString());
        original?.call(element, builtOnce);
      };
      addTearDown(() => fw.debugOnRebuildDirtyWidget = original);
      for (var i = 0; i < 12; i++) {
        await gesture.moveBy(const Offset(4, 2));
        await tester.pump();
      }
      fw.debugOnRebuildDirtyWidget = original;
      final after = tester.getRect(filesWindow());
      expect(after.topLeft - before.topLeft, const Offset(48, 24));
      expect(after.size, before.size);
      expect(rebuilds, isNot(contains('_DesktopWindows')));
      expect(rebuilds, isNot(contains('_FilesPanel')));
      await gesture.up();
      await tester.pumpAndSettle();
      // Resize after moving must use the new location, not the old captured rect.
      final handle = find.byKey(
        ValueKey('resize-${filesWindowId(tester)}-1.0-1.0'),
      );
      await tester.dragFrom(tester.getCenter(handle), const Offset(-60, -40));
      await tester.pumpAndSettle();
      expect(tester.getRect(filesWindow()).topLeft, after.topLeft);
      expect(tester.getSize(filesWindow()).width, lessThan(after.width));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
}
