import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/excel_file.dart';

const _contentTypes = '''<?xml version="1.0" encoding="UTF-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
</Types>''';

const _workbook = '''<?xml version="1.0" encoding="UTF-8"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<sheets><sheet name="预算" sheetId="1" r:id="rId1"/></sheets>
</workbook>''';

const _rels = '''<?xml version="1.0" encoding="UTF-8"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
</Relationships>''';

const _sharedStrings = '''<?xml version="1.0" encoding="UTF-8"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="2" uniqueCount="2">
<si><t>项目</t></si>
<si><t>金额</t></si>
</sst>''';

const _sheet = '''<?xml version="1.0" encoding="UTF-8"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<dimension ref="A1:C3"/>
<cols><col min="1" max="1" width="18" customWidth="1"/></cols>
<sheetData>
<row r="1" ht="22" customHeight="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
<row r="2"><c r="A2" t="s"><v>0</v></c><c r="B2" s="2"><v>1234.5</v></c><c r="C2"><f>B2*2</f><v>2469</v></c></row>
<row r="3"><c r="A3" t="inlineStr"><is><t>备注 &amp; 说明</t></is></c><c r="B3"><v>7</v></c></row>
</sheetData>
<mergeCells count="1"><mergeCell ref="A1:B1"/></mergeCells>
</worksheet>''';

Uint8List sampleXlsx() {
  final archive = Archive();
  void add(String name, String content) {
    final bytes = utf8.encode(content);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  add('[Content_Types].xml', _contentTypes);
  add('xl/workbook.xml', _workbook);
  add('xl/_rels/workbook.xml.rels', _rels);
  add('xl/sharedStrings.xml', _sharedStrings);
  add('xl/worksheets/sheet1.xml', _sheet);
  return ZipEncoder().encodeBytes(archive);
}

void main() {
  test('解析 xlsx：共享字符串、数值、公式、内联字符串、样式', () {
    final book = ExcelWorkbook.parse(sampleXlsx());
    expect(book.sheets, hasLength(1));
    final sheet = book.sheets.single;
    expect(sheet.name, '预算');
    expect(sheet.valueAt(1, 1), '项目');
    expect(sheet.valueAt(1, 2), '金额');
    expect(sheet.valueAt(2, 1), '项目');
    expect(sheet.valueAt(2, 2), '1234.5');
    expect(sheet.valueAt(2, 3), '=B2*2');
    expect(sheet.valueAt(3, 1), '备注 & 说明');
    expect(sheet.valueAt(3, 2), '7');
    expect(sheet.maxRow, 3);
    expect(sheet.maxColumn, 3);
    expect(book.dirty, isFalse);
  });

  test('改单元格后保存，再解析能读到新值且保留原有内容', () {
    final book = ExcelWorkbook.parse(sampleXlsx());
    final sheet = book.sheets.single;
    sheet.setValue(2, 2, '9999');
    sheet.setValue(3, 1, '改过的备注');
    sheet.setValue(4, 1, '新增行');
    expect(book.dirty, isTrue);

    final bytes = book.build();
    final again = ExcelWorkbook.parse(bytes).sheets.single;
    expect(again.valueAt(2, 2), '9999');
    expect(again.valueAt(3, 1), '改过的备注');
    expect(again.valueAt(4, 1), '新增行');
    // 没改的内容保持原样。
    expect(again.valueAt(1, 1), '项目');
    expect(again.valueAt(2, 3), '=B2*2');
    expect(again.valueAt(3, 2), '7');
  });

  test('保存时只重写改动的工作表，其它部件原样保留', () {
    final original = sampleXlsx();
    final book = ExcelWorkbook.parse(original);
    book.sheets.single.setValue(2, 2, '1');
    final rebuilt = ZipDecoder().decodeBytes(book.build());
    final before = ZipDecoder().decodeBytes(original);
    String text(Archive a, String name) =>
        utf8.decode(a.findFile(name)!.content);
    expect(text(rebuilt, 'xl/workbook.xml'), text(before, 'xl/workbook.xml'));
    expect(
      text(rebuilt, 'xl/sharedStrings.xml'),
      text(before, 'xl/sharedStrings.xml'),
    );
    // 工作表的样式索引、行高、列宽、合并单元格都保留。
    final sheetXml = text(rebuilt, 'xl/worksheets/sheet1.xml');
    expect(sheetXml, contains('s="2"'));
    expect(sheetXml, contains('ht="22"'));
    expect(sheetXml, contains('width="18"'));
    expect(sheetXml, contains('<mergeCell ref="A1:B1"/>'));
    expect(sheetXml, contains('<v>1</v>'));
  });

  test('文本数字不会被当成数值写回', () {
    final book = ExcelWorkbook.parse(sampleXlsx());
    final sheet = book.sheets.single;
    // A1 原本是共享字符串（文本），改成 "007" 仍应是文本单元格。
    sheet.setValue(1, 1, '007');
    final again = ExcelWorkbook.parse(book.build()).sheets.single;
    expect(again.valueAt(1, 1), '007');
    final xml = utf8.decode(
      ZipDecoder()
          .decodeBytes(book.build())
          .findFile('xl/worksheets/sheet1.xml')!
          .content,
    );
    expect(xml, contains('t="inlineStr"'));
  });

  test('非 xlsx 字节给出可读错误', () {
    expect(
      () => ExcelWorkbook.parse(Uint8List.fromList(utf8.encode('not a zip'))),
      throwsA(isA<FormatException>()),
    );
  });

  test('列名与单元格引用互转', () {
    expect(columnName(1), 'A');
    expect(columnName(26), 'Z');
    expect(columnName(27), 'AA');
    expect(columnName(52), 'AZ');
    expect(cellRef(3, 28), 'AB3');
    expect(parseCellRef('AB12'), (row: 12, column: 28));
    expect(parseCellRef('bogus'), isNull);
  });
}
