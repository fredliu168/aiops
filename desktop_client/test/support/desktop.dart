import 'package:flutter/widgets.dart' show ValueKey;
import 'package:flutter_test/flutter_test.dart';

Future<void> openServersFromDesktop(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('desktop-servers')));
  await tester.pumpAndSettle();
}
