import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_rename_test.dart' show RenameApi, openFiles;

class AdministratorReadApi extends RenameApi {
  @override
  String? get adminUsername => 'admin';
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    if (operation['op'] == 'range') {
      calls.add(operation);
      return {
        'data': operation['probe'] == true
            ? ''
            : base64Encode(utf8.encode('hello')),
        'total': 5,
        'version': 'host-version',
      };
    }
    return super.call(operation, prefix: prefix);
  }
}

void main() {
  testWidgets(
    'administrator text editor uses host ranges instead of user transfer tickets',
    (tester) async {
      final api = AdministratorReadApi();
      await openFiles(tester, api);
      final file = find.text('readme.txt').last;
      await tester.tap(file);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(file);
      await tester.pumpAndSettle();
      expect(find.byType(FileCodeEditorWindow), findsOneWidget);
      expect(api.calls.any((operation) => operation['op'] == 'range'), isTrue);
      expect(
        api.calls.any((operation) => operation['op'] == 'transfer'),
        isFalse,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}
