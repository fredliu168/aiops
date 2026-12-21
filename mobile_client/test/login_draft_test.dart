import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/login_draft.dart';
import 'package:xingxun_mobile/main.dart';

class _DelayedDrafts extends LoginDraftStore {
  final result = Completer<LoginDraft?>();

  @override
  Future<LoginDraft?> take() => result.future;
}

void main() {
  const store = LoginDraftStore();
  const draft = (address: 'https://draft.invalid', secret: '123abc');
  late Map<String, String> data;

  setUp(() {
    data = {};
    FlutterSecureStorage.setMockInitialValues(data);
  });

  test('登录草稿只恢复一次，保留仅填写一个字段的输入', () async {
    for (final entry in [
      draft,
      (address: draft.address, secret: ''),
      (address: '', secret: draft.secret),
    ]) {
      await store.save(entry);
      expect(await store.take(), entry);
      expect(data, isEmpty);
      expect(await store.take(), isNull);
    }
  });

  test('不恢复过期或异常时间的草稿，读取后删除', () async {
    for (final offset in [
      -LoginDraftStore.lifetime,
      const Duration(hours: 1),
    ]) {
      await store.save(draft);
      final key = data.keys.single;
      final record = jsonDecode(data[key]!) as Map<String, dynamic>;
      record['savedAt'] = DateTime.now().add(offset).millisecondsSinceEpoch;
      data[key] = jsonEncode(record);
      expect(await store.take(), isNull);
      expect(data, isEmpty);
    }
  });

  test('损坏的登录草稿不阻塞启动', () async {
    for (final value in ['{', '{}', 'null', '{"savedAt":false}']) {
      await store.save(draft);
      data[data.keys.single] = value;
      expect(await store.take(), isNull);
      expect(data, isEmpty);
    }
  });

  testWidgets('读取草稿时已开始输入，不覆盖新地址或带入旧密钥', (tester) async {
    final delayed = _DelayedDrafts();
    await tester.pumpWidget(MaterialApp(home: Login(drafts: delayed)));
    final fields = find.byType(TextField);
    const newAddress = 'https://other.invalid';
    await tester.enterText(fields.first, newAddress);
    delayed.result.complete(draft);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(fields.first).controller!.text, newAddress);
    expect(tester.widget<TextField>(fields.last).controller!.text, isEmpty);
  });

  testWidgets('安全存储不可用时，切换后仍保留内存中的输入', (tester) async {
    final delayed = _DelayedDrafts();
    await tester.pumpWidget(MaterialApp(home: Login(drafts: delayed)));
    delayed.result.completeError(StateError('unavailable'));
    await tester.pumpAndSettle();
    expect(find.textContaining('本机安全存储暂不可用'), findsOneWidget);
    final secret = find.byType(TextField).last;
    await tester.enterText(secret, draft.secret);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(secret).controller!.text, draft.secret);
  });
}
