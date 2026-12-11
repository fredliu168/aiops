import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

class ApprovalApi extends Fake implements ServerApi {
  final calls = <Map<String, Object?>>[];
  @override
  ServerProfile get profile => const ServerProfile(
    id: 'test',
    name: 'test',
    origin: 'https://localhost',
  );
  @override
  String? get adminUsername => 'admin';
  @override
  Future<Map<String, dynamic>> approveAdministratorOperation(
    Map<String, Object?> operation,
    String password,
  ) async {
    expect(password, 'test-password');
    calls.add(operation);
    return {'approval': 'single-use', 'operation': operation};
  }
}

void main() {
  testWidgets('approval freezes the preview and sends the password once', (
    tester,
  ) async {
    final api = ApprovalApi();
    final operation = <String, Object?>{
      'action': 'docker_restart',
      'id': 'original',
    };
    Map<String, dynamic>? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await confirmAdministratorOperation(
                context,
                api,
                operation,
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    operation['id'] = 'changed';
    await tester.enterText(find.byType(TextField), 'test-password');
    await tester.tap(find.text('批准本次操作'));
    await tester.pumpAndSettle();
    expect(api.calls.single['id'], 'original');
    expect(result?['approval'], 'single-use');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('cancelling an approval sends no request', (tester) async {
    final api = ApprovalApi();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => confirmAdministratorOperation(context, api, {
              'action': 'docker_restart',
              'id': 'test',
            }),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(api.calls, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
