/// 直接在客户端读写 `.xlsx`（Office Open XML）表格。
///
/// 目标不是做一个完整的电子表格程序，而是「打开现有表格、看内容、改单元格、
/// 原样保存回去」：
///
///  - 解析时把每个 `<c>` 单元格的原始 XML 一起留着；
///  - 保存时只重写改动过的单元格，未改动的单元格、行高、样式索引、合并单元格、
///    公式等全部按原样写回，因此样式不会丢；
///  - 只替换工作表里的 `<sheetData>`，其余部件（workbook、styles、theme、
///    sharedStrings 等）原封不动地重新打包。
///
/// 这里只做纯数据转换，不依赖 Flutter，方便单独测试。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

/// 一列宽度的默认字符数。
const _defaultColumnWidth = 14.0;

/// 单元格里的值类型，决定回写时用哪种 `<c>` 形态。
enum ExcelValueKind { text, number, bool, formula, empty }

/// 一个单元格。
class ExcelCell {
  ExcelCell({
    required this.ref,
    required this.row,
    required this.column,
    required this.raw,
    required this.text,
    this.attributes = '',
    this.kind = ExcelValueKind.text,
  });

  /// A1 形式的引用。
  final String ref;
  final int row;
  final int column;

  /// 原始 `<c ...>...</c>`，未改动时原样写回。
  final String raw;

  /// 展示/编辑用的文本。
  String text;

  /// `<c>` 上的属性（除 r 以外），例如样式索引 `s="3"`。
  final String attributes;

  ExcelValueKind kind;

  bool dirty = false;
}

/// 一行。
class ExcelRow {
  ExcelRow({
    required this.index,
    required this.attributes,
    required this.cells,
  });
  final int index;

  /// `<row>` 上的属性（行高、隐藏等），原样写回。
  final String attributes;
  final Map<int, ExcelCell> cells;
}

/// 一个工作表。
class ExcelSheet {
  ExcelSheet({
    required this.name,
    required this.entryPath,
    required this.rows,
    required this.rawPrefix,
    required this.rawSuffix,
    required this.maxRow,
    required this.maxColumn,
  });

  final String name;

  /// 这个工作表在 zip 里的路径，例如 `xl/worksheets/sheet1.xml`。
  final String entryPath;
  final Map<int, ExcelRow> rows;

  /// `<sheetData>` 前后的 XML，原样保留（维度、列宽、合并单元格等都在里面）。
  final String rawPrefix;
  final String rawSuffix;
  int maxRow;
  int maxColumn;

  /// 读出某个单元格的文本；越界返回空串。
  String valueAt(int row, int column) => rows[row]?.cells[column]?.text ?? '';

  /// 取或创建单元格，用于编辑。
  ExcelCell touch(int row, int column) {
    final line = rows.putIfAbsent(
      row,
      () => ExcelRow(index: row, attributes: '', cells: {}),
    );
    final cell = line.cells.putIfAbsent(
      column,
      () => ExcelCell(
        ref: cellRef(row, column),
        row: row,
        column: column,
        raw: '',
        text: '',
        kind: ExcelValueKind.empty,
      ),
    );
    if (row > maxRow) maxRow = row;
    if (column > maxColumn) maxColumn = column;
    return cell;
  }

  void setValue(int row, int column, String text) {
    final cell = touch(row, column);
    if (cell.text == text) return;
    cell.text = text;
    cell.dirty = true;
  }

  bool get dirty => rows.values.any((r) => r.cells.values.any((c) => c.dirty));
}

/// 解析好的工作簿，可以在改完之后重新打包成 xlsx。
class ExcelWorkbook {
  ExcelWorkbook._(this._archive, this.sheets);

  final Archive _archive;
  final List<ExcelSheet> sheets;

  bool get dirty => sheets.any((s) => s.dirty);

  /// 解析 xlsx 字节；不是有效的 xlsx 时抛出 [FormatException]。
  static ExcelWorkbook parse(Uint8List bytes) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (error) {
      throw const FormatException('不是有效的 xlsx（zip 结构无法解析）');
    }
    final workbookFile = archive.findFile('xl/workbook.xml');
    if (workbookFile == null) {
      throw const FormatException('不是有效的 xlsx（缺少 xl/workbook.xml）');
    }
    final workbookXml = _utf8(workbookFile);
    final relationships = <String, String>{};
    final relFile = archive.findFile('xl/_rels/workbook.xml.rels');
    if (relFile != null) {
      for (final node in _elements(_utf8(relFile), 'Relationship')) {
        final id = node.getAttribute('Id');
        final target = node.getAttribute('Target');
        if (id == null || target == null) continue;
        relationships[id] = target.startsWith('/')
            ? target.substring(1)
            : 'xl/${target.replaceFirst('../', '')}';
      }
    }
    final sharedStrings = _readSharedStrings(archive);
    final sheets = <ExcelSheet>[];
    for (final node in _elements(workbookXml, 'sheet')) {
      final name = node.getAttribute('name') ?? 'Sheet${sheets.length + 1}';
      final relId =
          node.getAttribute('r:id') ??
          node.getAttribute('id', namespace: _officeRelationships);
      final target = relId == null ? null : relationships[relId];
      final path = target ?? 'xl/worksheets/sheet${sheets.length + 1}.xml';
      final file = archive.findFile(path);
      if (file == null) continue;
      sheets.add(_parseSheet(name, path, _utf8(file), sharedStrings));
    }
    if (sheets.isEmpty) throw const FormatException('这个 xlsx 里没有工作表');
    return ExcelWorkbook._(archive, sheets);
  }

  /// 把改动写回，生成新的 xlsx 字节。
  Uint8List build() {
    final rebuilt = Archive();
    final replaced = <String, String>{
      for (final sheet in sheets)
        if (sheet.dirty) sheet.entryPath: _serializeSheet(sheet),
    };
    for (final file in _archive.files) {
      if (file.isFile) {
        final content = replaced.containsKey(file.name)
            ? utf8.encode(replaced[file.name]!)
            : file.content;
        rebuilt.addFile(ArchiveFile(file.name, content.length, content));
      } else {
        rebuilt.addFile(ArchiveFile(file.name, 0, const <int>[]));
      }
    }
    final encoded = ZipEncoder().encodeBytes(rebuilt);
    if (encoded.isEmpty) throw StateError('打包 xlsx 失败');
    return encoded;
  }
}

const _officeRelationships =
    'http://schemas.openxmlformats.org/officeDocument/2006/relationships';

String _utf8(ArchiveFile file) =>
    utf8.decode(file.content, allowMalformed: true);

Iterable<XmlElement> _elements(String xml, String name) {
  try {
    return XmlDocument.parse(xml).findAllElements(name).toList();
  } on XmlException {
    return const <XmlElement>[];
  }
}

List<String> _readSharedStrings(Archive archive) {
  final file = archive.findFile('xl/sharedStrings.xml');
  if (file == null) return const [];
  final values = <String>[];
  for (final si in _elements(_utf8(file), 'si')) {
    values.add(_textOf(si));
  }
  return values;
}

/// 取一段 XML 里所有 `<t>` 的文字，Excel 会把富文本拆成多个 run。
String _textOf(XmlElement element) {
  final buffer = StringBuffer();
  for (final t in element.findAllElements('t')) {
    buffer.write(t.innerText);
  }
  return buffer.toString();
}

/// 列号（从 1 开始）转 A1 里的字母部分。
String columnName(int column) {
  var value = column;
  final buffer = StringBuffer();
  while (value > 0) {
    final remainder = (value - 1) % 26;
    buffer.write(String.fromCharCode(0x41 + remainder));
    value = (value - 1) ~/ 26;
  }
  return buffer.toString().split('').reversed.join();
}

/// A1 形式引用。
String cellRef(int row, int column) => '${columnName(column)}$row';

/// 解析 A1 引用，返回 (行, 列)；无法解析返回 null。
({int row, int column})? parseCellRef(String ref) {
  final match = RegExp(r'^([A-Z]+)(\d+)$').firstMatch(ref.toUpperCase());
  if (match == null) return null;
  var column = 0;
  for (final code in match.group(1)!.codeUnits) {
    column = column * 26 + (code - 0x40);
  }
  final row = int.tryParse(match.group(2)!);
  if (row == null) return null;
  return (row: row, column: column);
}

ExcelSheet _parseSheet(
  String name,
  String path,
  String xml,
  List<String> sharedStrings,
) {
  final startTag = RegExp(r'<sheetData\s*/>').firstMatch(xml);
  var prefix = xml;
  var suffix = '';
  var body = '';
  if (startTag != null) {
    prefix = xml.substring(0, startTag.start);
    suffix = xml.substring(startTag.end);
  } else {
    final open = RegExp(r'<sheetData[^>]*>').firstMatch(xml);
    final close = xml.lastIndexOf('</sheetData>');
    if (open != null && close > open.end) {
      prefix = xml.substring(0, open.end);
      body = xml.substring(open.end, close);
      suffix = xml.substring(close);
    }
  }

  final rows = <int, ExcelRow>{};
  var maxRow = 0, maxColumn = 0;
  final rowPattern = RegExp(r'<row\b([^>]*?)(/>|>(.*?)</row>)', dotAll: true);
  for (final rowMatch in rowPattern.allMatches(body)) {
    final attributes = rowMatch.group(1) ?? '';
    final rowNumber = int.tryParse(
      RegExp(r'r="(\d+)"').firstMatch(attributes)?.group(1) ?? '',
    );
    if (rowNumber == null) continue;
    final line = ExcelRow(index: rowNumber, attributes: attributes, cells: {});
    final cellPattern = RegExp(r'<c\b([^>]*?)(/>|>(.*?)</c>)', dotAll: true);
    for (final cellMatch in cellPattern.allMatches(rowMatch.group(3) ?? '')) {
      final attributes = cellMatch.group(1) ?? '';
      final raw = cellMatch.group(0)!;
      final ref =
          RegExp(r'r="([A-Z]+\d+)"').firstMatch(attributes)?.group(1) ??
          cellRef(rowNumber, line.cells.length + 1);
      final position = parseCellRef(ref);
      if (position == null) continue;
      final inner = cellMatch.group(3) ?? '';
      final type = RegExp(r't="([^"]+)"').firstMatch(attributes)?.group(1);
      final formula =
          RegExp(
            r'<f\b[^>]*>(.*?)</f>',
            dotAll: true,
          ).firstMatch(inner)?.group(1) ??
          (inner.contains('<f') ? '' : null);
      final valueText = RegExp(
        r'<v>(.*?)</v>',
        dotAll: true,
      ).firstMatch(inner)?.group(1);
      final inlineText = RegExp(
        r'<is>(.*?)</is>',
        dotAll: true,
      ).firstMatch(inner)?.group(1);
      final String text;
      final ExcelValueKind kind;
      if (inlineText != null) {
        text = _decodeEntities(
          RegExp(
                r'<t[^>]*>(.*?)</t>',
                dotAll: true,
              ).firstMatch(inlineText)?.group(1) ??
              '',
        );
        kind = ExcelValueKind.text;
      } else if (formula != null && formula.isNotEmpty) {
        text = '=$formula';
        kind = ExcelValueKind.formula;
      } else if (valueText == null) {
        text = '';
        kind = ExcelValueKind.empty;
      } else if (type == 's') {
        final index = int.tryParse(valueText.trim());
        text = index != null && index >= 0 && index < sharedStrings.length
            ? sharedStrings[index]
            : '';
        kind = ExcelValueKind.text;
      } else if (type == 'b') {
        text = valueText.trim() == '1' ? 'TRUE' : 'FALSE';
        kind = ExcelValueKind.bool;
      } else if (type == 'str') {
        text = _decodeEntities(valueText);
        kind = ExcelValueKind.text;
      } else {
        text = _decodeEntities(valueText);
        kind = ExcelValueKind.number;
      }
      final cell = ExcelCell(
        ref: ref,
        row: position.row,
        column: position.column,
        raw: raw,
        text: text,
        attributes: attributes.replaceFirst(RegExp(r'\s*r="[^"]*"'), ''),
        kind: kind,
      );
      line.cells[position.column] = cell;
      if (position.column > maxColumn) maxColumn = position.column;
    }
    rows[rowNumber] = line;
    if (rowNumber > maxRow) maxRow = rowNumber;
  }
  return ExcelSheet(
    name: name,
    entryPath: path,
    rows: rows,
    rawPrefix: prefix,
    rawSuffix: suffix,
    maxRow: maxRow,
    maxColumn: maxColumn,
  );
}

String _decodeEntities(String value) => value
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

String _escape(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// 重写 `<sheetData>`：未改动的单元格写回原始 XML，改动的按类型重新生成。
String _serializeSheet(ExcelSheet sheet) {
  final buffer = StringBuffer(sheet.rawPrefix);
  final rowIndexes = sheet.rows.keys.toList()..sort();
  for (final index in rowIndexes) {
    final row = sheet.rows[index]!;
    final attributes = row.attributes.isEmpty ? ' r="$index"' : row.attributes;
    final cells = row.cells.keys.toList()..sort();
    if (cells.isEmpty) {
      buffer.write('<row$attributes/>');
      continue;
    }
    buffer.write('<row$attributes>');
    for (final column in cells) {
      buffer.write(_serializeCell(row.cells[column]!));
    }
    buffer.write('</row>');
  }
  buffer.write(sheet.rawSuffix);
  return buffer.toString();
}

String _serializeCell(ExcelCell cell) {
  if (!cell.dirty && cell.raw.isNotEmpty) return cell.raw;
  final style = cell.attributes.trim().isEmpty
      ? ''
      : ' ${cell.attributes.trim()}';
  final text = cell.text;
  if (text.isEmpty) return '<c r="${cell.ref}"$style/>';
  // 数值单元格写数字，其它一律写内联字符串（不动 sharedStrings，保证带前导零的
  // 文本、日期样式等不被破坏）。
  final numeric =
      cell.kind != ExcelValueKind.text && num.tryParse(text) != null;
  if (numeric) return '<c r="${cell.ref}"$style><v>$text</v></c>';
  return '<c r="${cell.ref}"$style t="inlineStr"><is><t xml:space="preserve">${_escape(text)}</t></is></c>';
}

/// 打开 xlsx 时用来估算列宽的字符数。
double suggestColumnWidth(ExcelSheet sheet, int column) {
  var width = _defaultColumnWidth;
  for (final row in sheet.rows.values) {
    final text = row.cells[column]?.text ?? '';
    if (text.isEmpty) continue;
    // 中文按两个字符宽估。
    var units = 0;
    for (final rune in text.runes) {
      units += rune > 0x2e80 ? 2 : 1;
    }
    final candidate = (units * 1.1).clamp(_defaultColumnWidth, 40.0);
    if (candidate > width) width = candidate.toDouble();
  }
  return width;
}
