import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart' as pdf;
import 'package:xingxun_desktop/main.dart';

import 'files_rename_test.dart' show RenameApi, openFiles;

Uint8List samplePdf() {
  final content = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[0];
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Length 38 >>\nstream\nBT /F1 18 Tf 30 350 Td (PDF test) Tj ET\nendstream',
  ];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(content.length);
    content.write('${i + 1} 0 obj\n${objects[i]}\nendobj\n');
  }
  final xref = content.length;
  content.write('xref\n0 6\n0000000000 65535 f \n');
  for (final offset in offsets.skip(1)) {
    content.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  content.write(
    'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n',
  );
  return Uint8List.fromList(ascii.encode(content.toString()));
}

class PdfApi extends RenameApi {
  @override
  String? get adminUsername => 'admin';

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'range') {
      calls.add(op);
      return {
        'data': op['probe'] == true ? '' : base64Encode(samplePdf()),
        'total': samplePdf().length,
        'version': 'pdf-version',
      };
    }
    final result = await super.call(op, prefix: prefix);
    if (op['op'] == 'home' || op['op'] == 'page') {
      result['entries'][1]['name'] = 'manual.PDF';
    }
    return result;
  }
}

void main() {
  setUpAll(() => pdf.pdfrxInitialize());

  test('native PDF engine opens and renders a page', () async {
    final document = await pdf.PdfDocument.openData(samplePdf());
    try {
      expect(document.pages.length, 1);
      final image = await document.pages.first.render(width: 150, height: 200);
      expect(image, isNotNull);
      expect(image!.pixels, isNotEmpty);
      image.dispose();
      final text = await document.pages.first.loadText();
      expect(text?.fullText, contains('PDF test'));
    } finally {
      await document.dispose();
    }
  });

  testWidgets(
    'administrator PDF opens the built-in reader through host ranges',
    (tester) async {
      final api = PdfApi();
      await openFiles(tester, api);
      final file = find.text('manual.PDF').last;
      await tester.tap(file);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(file);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PdfReaderWindow), findsOneWidget);
      expect(find.byType(pdf.PdfViewer), findsOneWidget);
      expect(api.calls.any((op) => op['op'] == 'range'), isTrue);
      expect(api.calls.any((op) => op['op'] == 'transfer'), isFalse);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
    },
  );
}
