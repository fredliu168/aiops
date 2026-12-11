import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

class DockerApi extends Fake implements ServerApi {
  @override
  String? get adminUsername => null;
  final calls = <Map<String, Object?>>[];
  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    calls.add(op);
    return switch (op['action']) {
      'containers' => [
        for (final state in ['running', 'exited'])
          {'ID': state, 'Names': state, 'State': state, 'Status': state},
      ],
      'images' => [
        {
          'ID': 'test-image',
          'Repository': 'repo',
          'Tag': 'latest',
          'Size': '1MB',
        },
      ],
      'remove' || 'load' => true,
      _ => throw StateError('unexpected operation $op'),
    };
  }
}

void main() {
  testWidgets(
    'bulk deletion excludes running containers and image import uses server path',
    (tester) async {
      final api = DockerApi();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DockerPanel(api: api, notify: (_) {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(Checkbox).first);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('删除所选（1）'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(
        api.calls.where((c) => c['action'] == 'remove').single['id'],
        'exited',
      );
      await tester.tap(find.text('镜像'));
      await tester.pumpAndSettle();
      expect(find.text('repo'), findsOneWidget);
      await tester.tap(find.text('从服务器路径导入'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).last, 'archive.tar');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(
        api.calls.where((c) => c['action'] == 'load').single['path'],
        'archive.tar',
      );
    },
  );
}
