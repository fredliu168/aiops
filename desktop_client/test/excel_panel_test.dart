import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/excel_file.dart';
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
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
</Relationships>''');
  add('xl/worksheets/sheet1.xml', '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<sheetData>
<row r="1"><c r="A1" t="inlineStr"><is><t>项目</t></is></c><c r="B1" t="inlineStr"><is><t>金额</t></is></c></row>
<row r="2"><c r="A2" t="inlineStr"><is><t>差旅</t></is></c><c r="B2"><v>1200</v></c></row>
</sheetData></worksheet>''');
  return ZipEncoder().encodeBytes(archive);
}

Future<void> pumpWindow(
  WidgetTester tester, {
  required Uint8List bytes,
  required Future<void> Function(Uint8List) onSave,
}) async {
  tester.view.physicalSize = const Size(1200, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ExcelEditorWindow(
          name: '预算.xlsx',
          path: '/data/预算.xlsx',
          bytes: bytes,
          onSave: onSave,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('打开 xlsx 显示表格内容', (tester) async {
    await pumpWindow(tester, bytes: sampleXlsx(), onSave: (_) async {});

    expect(find.text('预算.xlsx'), findsOneWidget);
    expect(find.text('项目'), findsWidgets);
    expect(find.text('金额'), findsWidgets);
    expect(find.text('差旅'), findsWidgets);
    expect(find.text('1200'), findsWidgets);
    // 列标题与行号。
    expect(find.text('A'), findsOneWidget);
    expect(find.text('B'), findsOneWidget);
    expect(find.text('2'), findsWidgets);
    // 未修改时没有星号。
    expect(find.text(' *'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('修改单元格后标题出现星号，⌘S 保存并清除星号', (tester) async {
    final saved = <Uint8List>[];
    await pumpWindow(
      tester,
      bytes: sampleXlsx(),
      onSave: (bytes) async => saved.add(bytes),
    );

    // 先选中 A2（差的单元格），再改内容。
    await tester.tap(find.text('差旅').first);
    await tester.pump();
    final input = find.byKey(const ValueKey('excel-cell-input'));
    await tester.enterText(input, '差旅 2000');
    await tester.pump();
    expect(find.text(' *'), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();

    expect(saved, hasLength(1), reason: '⌘S 应触发保存');
    final again = ExcelWorkbook.parse(saved.single).sheets.single;
    expect(again.valueAt(2, 1), '差旅 2000');
    expect(again.valueAt(1, 2), '金额');
    expect(find.text(' *'), findsNothing, reason: '保存后星号应消失');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('点击单元格会把内容带进编辑框', (tester) async {
    await pumpWindow(tester, bytes: sampleXlsx(), onSave: (_) async {});
    final input = tester.widget<TextField>(
      find.byKey(const ValueKey('excel-cell-input')),
    );
    // 默认停在 A1。
    expect(input.controller?.text, '项目');

    await tester.tap(find.text('1200').first);
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('excel-cell-input')))
          .controller
          ?.text,
      '1200',
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('非 xlsx 内容给出可读提示', (tester) async {
    await pumpWindow(
      tester,
      bytes: Uint8List.fromList(utf8.encode('not a zip')),
      onSave: (_) async {},
    );
    expect(find.textContaining('无法作为表格打开'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('关闭按钮走外部回调，不会擅自弹出路由', (tester) async {
    var closed = 0;
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                const Text('底层页面'),
                Expanded(
                  child: ExcelEditorWindow(
                    name: '预算.xlsx',
                    path: '/data/预算.xlsx',
                    bytes: sampleXlsx(),
                    onSave: (_) async {},
                    onClose: () => closed++,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(closed, 1, reason: '关闭应交给外部（浮层）而不是 Navigator.pop');
    // 底层页面必须还在，没有黑屏。
    expect(find.text('底层页面'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
