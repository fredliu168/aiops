import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  for (final ext in ['PDF', 'doc', 'DOCX', 'xls', 'XLSX', 'xlsm']) {
    testWidgets('$ext 共用文件浮窗，移动、最大化、最小化、恢复和关闭不重建文档', (t) async {
      t.view.physicalSize = const Size(1400, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        calls.add(call.method);
        if (call.method == 'create') {
          expect(
            call.arguments['viewType'],
            ext == 'PDF' ? 'xingxun/pdf' : 'xingxun/office',
          );
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );
      SharedPreferences.setMockInitialValues({'ui.desktop': true});
      await t.pumpWidget(const XingxunDesktopApp());
      await t.pumpAndSettle();
      openDocumentFileWindow(
        t.element(find.byKey(const Key('desktop-surface'))),
        name: 'sample.$ext',
        path: '/data/sample.$ext',
        bytes: Uint8List.fromList('%PDF-1.7'.codeUnits),
      );
      await t.pumpAndSettle();
      final frame = find.byKey(const Key('file-window-frame'));
      final start = t.getRect(frame);
      await t.drag(
        find.byKey(const Key('file-window-title')),
        const Offset(60, 40),
      );
      await t.pumpAndSettle();
      final moved = t.getRect(frame);
      expect(moved.left, greaterThan(start.left));
      await t.tap(find.byTooltip('最大化'));
      await t.pumpAndSettle();
      expect(t.getSize(frame).width, greaterThan(moved.width));
      await t.tap(find.byTooltip('还原'));
      await t.pumpAndSettle();
      expect(t.getRect(frame), moved);
      await t.tap(find.byTooltip('最小化'));
      await t.pumpAndSettle();
      expect(frame, findsNothing);
      await t.tap(find.byTooltip('sample.$ext'));
      await t.pumpAndSettle();
      expect(t.getRect(frame), moved);
      await t.tap(find.byTooltip('关闭'));
      await t.pumpAndSettle();
      expect(frame, findsNothing);
      expect(find.byTooltip('sample.$ext'), findsNothing);
      expect(calls.where((c) => c == 'create' || c == 'dispose'), [
        'create',
        'dispose',
      ]);
    });
  }
}
