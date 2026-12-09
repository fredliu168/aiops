import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

class TicketApi extends ServerApi {
  TicketApi()
    : super(
        ServerProfile(id: 'tickets', name: 'test', origin: 'http://localhost'),
        '17' * 32,
      );
  final calls = <String>[];
  Object? failure;
  bool malformed = false;
  int sequence = 0;
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    calls.add(operation['op'] as String);
    await Future<void>.delayed(Duration.zero);
    if (operation['op'] == 'browserproxy') return {'session': '23' * 32};
    if (failure != null) throw failure!;
    return {
      'sessions': List.generate(
        16,
        (_) => (++sequence).toRadixString(16).padLeft(64, '0'),
      ),
      'protocol': malformed ? 'unknown' : 'tcp.aesgcm.v2',
      'ttl_seconds': 30,
    };
  }
}

void main() {
  test('并发连接共享一次认证申请，每个票据只使用一次', () async {
    final api = TicketApi();
    addTearDown(api.close);
    final pool = BrowserProxyTickets(api);
    final tickets = await Future.wait(
      List.generate(10, (_) => pool.take('example.com', 443)),
    );
    expect(api.calls, ['browserproxytickets']);
    expect(tickets.map((t) => t.session).toSet(), hasLength(10));
    expect(tickets.every((t) => t.protocol == 'tcp.aesgcm.v2'), isTrue);
  });
  test('过期票据不能重用，多窗体共享同一个池', () async {
    final api = TicketApi();
    addTearDown(api.close);
    var now = Duration.zero;
    final pool = BrowserProxyTickets(api, clock: () => now);
    final first = await pool.take('example.com', 443);
    now = const Duration(seconds: 26);
    final second = await pool.take('localhost', 80);
    expect(api.calls, ['browserproxytickets', 'browserproxytickets']);
    expect(second.session, isNot(first.session));
    expect(
      identical(
        BrowserProxyTickets.forApi(api),
        BrowserProxyTickets.forApi(api),
      ),
      isTrue,
    );
  });
  test('旧服务端仅探测一次批量能力，然后兼容 v1', () async {
    final api = TicketApi()..failure = StateError('请求格式无效');
    addTearDown(api.close);
    final pool = BrowserProxyTickets(api);
    expect((await pool.take('localhost', 80)).protocol, 'tcp.aesgcm.v1');
    await pool.take('example.com', 443);
    expect(api.calls, ['browserproxytickets', 'browserproxy', 'browserproxy']);
  });
  test('网络、认证或格式错误不能降级到旧协议', () async {
    for (final failure in [StateError('密钥错误'), Exception('network'), null]) {
      final api = TicketApi()
        ..failure = failure
        ..malformed = failure == null;
      addTearDown(api.close);
      await expectLater(
        BrowserProxyTickets(api).take('example.com', 443),
        throwsA(anything),
      );
      expect(api.calls, ['browserproxytickets']);
    }
  });
}
