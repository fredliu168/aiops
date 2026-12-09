import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

Uint8List sampleXlsx() {
  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('xl/workbook.xml', '''<?xml version="1.0" encoding="UTF-8"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<sheets><sheet name="预算" sheetId="1" r:id="rId1"/></sheets></workbook>''');
  add('xl/_rels/workbook.xml.rels', '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="w" Target="worksheets/sheet1.xml"/>
</Relationships>''');
  add('xl/worksheets/sheet1.xml', '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
<row r="1"><c r="A1" t="inlineStr"><is><t>项目</t></is></c></row>
</sheetData></worksheet>''');
  return ZipEncoder().encodeBytes(archive);
}

void main() {
  testWidgets('浮层里的窗口不会吞掉窗口外的点击（点桌面仍能最小化）', (tester) async {
    var surfaceTaps = 0;
    final surface = OverlayEntry(
      builder: (_) => GestureDetector(
        key: const ValueKey('desktop-surface'),
        behavior: HitTestBehavior.opaque,
        onTap: () => surfaceTaps++,
        child: const SizedBox.expand(),
      ),
    );
    final floating = OverlayEntry(
      builder: (_) => ExcelEditorWindow(
        name: '预算.xlsx',
        path: '/data/预算.xlsx',
        bytes: sampleXlsx(),
        onSave: (_) async {},
      ),
    );
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () {
                final overlay = Overlay.of(context);
                overlay.insert(surface);
                overlay.insert(floating);
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.byType(ExcelEditorWindow), findsOneWidget);

    // 点窗口外的空白处：桌面层应该收到这次点击。
    await tester.tapAt(const Offset(1170, 770));
    await tester.pumpAndSettle();
    expect(surfaceTaps, 1, reason: '浮层窗口不能吞掉窗口外的手势，否则点桌面无法最小化');

    // 点窗口内部则不应该落到桌面上。
    await tester.tapAt(tester.getCenter(find.byType(ExcelEditorWindow)));
    await tester.pumpAndSettle();
    expect(surfaceTaps, 1, reason: '点窗口本体不该触发桌面');

    floating.remove();
    surface.remove();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  test('hideFloatingEditors 在没有浮层时也是安全的', () {
    expect(hideFloatingEditors, returnsNormally);
    expect(hideFloatingEditors, returnsNormally);
  });
}
