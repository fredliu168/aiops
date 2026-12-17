import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'files_cross_window_test.dart'
    show CrossWindowApi, boot, filesWindows, openRow;

class _SlowDirectoryApi extends CrossWindowApi {
  final resume = Completer<void>();
  final pages = <String?>[];
  bool deleting = false;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'home' && op['path'] == 'alpha') {
      final after = op['after'] as String?;
      pages.add(after);
      if (after != null) await resume.future;
      return {
        'workspace': 'alpha',
        'home_label': '/old',
        'entries': <Map<String, dynamic>>[
          if (after == null)
            for (int i = 0; i < 100; i++)
              {'kind': 'file', 'name': 'photo$i.jpg'},
        ],
        'next': after == null ? 'photo99.jpg' : 'unexpected',
      };
    }
    if (op['op'] == 'delete') {
      deleting = true;
      await resume.future;
      return true;
    }
    return super.call(op, prefix: prefix);
  }
}

Future<void> _press(WidgetTester tester, String label) async {
  await tester.tap(
    find.descendant(of: filesWindows(), matching: find.byTooltip(label)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('后退后刷新保留前进记录，改去另一目录则清除前进记录', (tester) async {
    final api = CrossWindowApi();
    await boot(tester, api);
    await openRow(tester, find.widgetWithText(ListTile, 'beta'));
    await openRow(tester, find.widgetWithText(ListTile, 'inner'));
    expect(find.text('c.txt'), findsOneWidget);

    await _press(tester, '后退');
    expect(find.text('b.txt'), findsOneWidget);
    await _press(tester, '刷新');
    await _press(tester, '前进');
    expect(find.text('c.txt'), findsOneWidget);
    await _press(tester, '后退');
    await _press(tester, '后退');
    expect(find.text('x.txt'), findsOneWidget);

    await openRow(tester, find.widgetWithText(ListTile, 'alpha'));
    expect(find.widgetWithText(TextButton, 'alpha'), findsOneWidget);
    api.calls.clear();
    await _press(tester, '前进');
    expect(api.calls.where((op) => op['op'] == 'home'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('新目录分页读取失败时仍可前进到原来的目录', (tester) async {
    final api = _SlowDirectoryApi();
    await boot(tester, api);
    await openRow(tester, find.widgetWithText(ListTile, 'beta'));
    await _press(tester, '后退');
    await openRow(tester, find.widgetWithText(ListTile, 'alpha'));
    api.resume.completeError(StateError('目录读取失败'));
    await tester.pumpAndSettle();
    expect(find.text('目录读取失败'), findsOneWidget);
    expect(find.text('x.txt'), findsOneWidget);

    await _press(tester, '前进');
    expect(find.text('b.txt'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final target in ['侧栏', '面包屑', '上一级']) {
    testWidgets('文件管理可从$target中断未完成的目录分页，迟到的响应不改变新目录', (tester) async {
      final api = _SlowDirectoryApi();
      await boot(tester, api);
      await openRow(tester, find.widgetWithText(ListTile, 'alpha'));
      expect(api.pages, [null, 'photo99.jpg']);
      expect(find.text('/old'), findsNothing);
      expect(find.text('photo0.jpg'), findsNothing);
      await tester.tap(switch (target) {
        '侧栏' => find.text('beta').first,
        '面包屑' => find.widgetWithText(TextButton, '/data'),
        _ => find.byTooltip('上一级'),
      });
      await tester.pumpAndSettle();
      final file = find.text(target == '侧栏' ? 'b.txt' : 'x.txt');
      expect(file, findsOneWidget);
      expect(find.text('正在处理'), findsNothing);
      api.resume.complete();
      await tester.pumpAndSettle();
      expect(api.pages, [null, 'photo99.jpg']);
      expect(file, findsOneWidget);
      expect(find.text('/old'), findsNothing);
      expect(find.text('只读'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('删除尚未结束时，侧栏、面包屑和上一级仍不可切换', (tester) async {
    final api = _SlowDirectoryApi();
    await boot(tester, api);
    await tester.tap(find.text('beta').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(api.deleting, isTrue);
    api.calls.clear();
    await tester.tap(find.text('全部文件'));
    await tester.tap(find.widgetWithText(TextButton, '/data'));
    await tester.tap(find.byTooltip('上一级'));
    api.resume.complete();
    await tester.pumpAndSettle();
    expect(api.calls.where((op) => op['op'] == 'home'), isEmpty);
    expect(find.widgetWithText(TextButton, 'beta'), findsOneWidget);
    expect(find.text('b.txt'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
