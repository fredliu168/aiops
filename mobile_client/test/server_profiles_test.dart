import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_mobile/login_draft.dart';
import 'package:xingxun_mobile/server_profiles.dart';

void main() {
  const store = ServerProfileStore();
  final firstKey = 'aB' * 32, secondKey = '01' * 32;
  const address = 'https://ops.example/api';
  late Map<String, String> data;

  setUp(() {
    data = {};
    FlutterSecureStorage.setMockInitialValues(data);
  });

  test('地址与密钥遵守连接校验，未命名时使用主机、端口和路径', () {
    final profile = ServerProfile(
      name: '  ',
      address: ' https://OPS.example:8443/api/ ',
      secret: ' $firstKey ',
    );
    expect(profile.name, isEmpty);
    expect(profile.address, 'https://ops.example:8443/api');
    expect(profile.label, 'ops.example:8443/api');
    expect(profile.secret, firstKey);
    expect(
      () => ServerProfile(
        name: '',
        address: 'http://ops.example',
        secret: firstKey,
      ),
      throwsFormatException,
    );
    for (final key in ['', 'abc', 'z' * 64, '0' * 65]) {
      expect(
        () => ServerProfile(name: '', address: address, secret: key),
        throwsFormatException,
      );
    }
  });

  test('同名不同端口或路径独立保存，更新和移除只按规范化地址匹配', () async {
    const otherPort = 'https://ops.example:8443/api';
    const otherPath = 'https://ops.example/alt';
    await Future.wait([
      for (final target in [address, otherPort, otherPath])
        store.save(
          ServerProfile(name: '节点', address: target, secret: firstKey),
        ),
    ]);
    expect(data.length, 3);
    await store.save(
      ServerProfile(
        name: ' A ',
        address: 'https://OPS.example:443/api///',
        secret: secondKey,
      ),
    );
    final profiles = await store.load();
    expect(profiles.map((p) => p.address), [address, otherPath, otherPort]);
    expect(profiles.first.label, 'A');
    expect(profiles.map((p) => p.secret), [secondKey, firstKey, firstKey]);

    await store.remove(' $address/ ');
    expect((await store.load()).map((p) => p.address), [otherPath, otherPort]);
  });

  test('钥匙串记录不含证书例外，增删不影响临时登录草稿', () async {
    const drafts = LoginDraftStore();
    const draft = (address: 'https://draft.example', secret: 'draft');
    await drafts.save(draft);
    final draftKey = data.keys.single;
    final profile = ServerProfile(
      name: '生产',
      address: address,
      secret: firstKey,
    );
    await store.save(profile);
    final entry = data.entries.singleWhere((e) => e.key != draftKey);
    expect(entry.key, isNot(contains('ops.example')));
    expect(entry.key, isNot(contains(firstKey)));
    expect(jsonDecode(entry.value), {
      'name': profile.name,
      'address': profile.address,
      'secret': profile.secret,
    });
    expect((await store.load()).single.label, '生产');
    await store.remove(address);
    expect(await store.load(), isEmpty);
    expect(await drafts.take(), draft);
  });

  test('损坏、地址错配或密钥无效的单条记录不影响其他服务器', () async {
    await store.save(
      ServerProfile(name: 'A', address: address, secret: firstKey),
    );
    final key = data.keys.single;
    const other = 'https://other.example';
    await store.save(
      ServerProfile(name: 'B', address: other, secret: secondKey),
    );
    for (final invalid in [
      '{',
      '{"address":false}',
      jsonEncode({'name': 'A', 'address': address, 'secret': 'abc'}),
      jsonEncode({'name': 'A', 'address': other, 'secret': firstKey}),
    ]) {
      data[key] = invalid;
      final remaining = (await store.load()).single;
      expect(remaining.address, other);
      expect(remaining.secret, secondKey);
    }
  });
}
