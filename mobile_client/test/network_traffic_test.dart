import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_mobile/network_traffic.dart';

String dev(String name, int rx, int tx) =>
    '  $name: $rx  23 0 0 0 0 0 0   $tx 99 0 0 0 0 0 0';

void main() {
  test('从 Linux 计数中提取收发字节，按桌面端口径过滤接口', () {
    final sample = TrafficSnapshot.parse(
      [
        '  3051.25 12121.47',
        'Inter-| Receive  |  Transmit',
        ' face |bytes  packets errs drop fifo frame compressed multicast',
        for (final name in [
          'lo',
          'veth89',
          'docker0',
          'cni0',
          'br-abc',
          'wg0',
          'tun1',
        ])
          dev(name, 123, 456),
        dev('ens3', 4294967296, 1024),
        dev('br0', 8, 12),
      ].join('\r\n'),
    );
    expect(sample.uptime, 3051.25);
    expect(sample.interfaces.keys, ['ens3', 'br0']);
    expect(sample.total, (rx: 4294967304, tx: 1036));
  });

  test('无有效计数时报告不可用，零流量保留为零', () {
    for (final invalid in [
      '',
      'NaN 3.25\n${dev("eth0", 1, 2)}',
      '50 21\n${dev("lo", 1, 2)}',
      '2 3\n  eth0: 1 2 3',
      '2 3\n${dev("eth0", -1, 0)}',
      '2 3\neth0: 123 1 2 3 4 5 6 7 bad 9 10 11 12 13 14 15',
    ]) {
      expect(() => TrafficSnapshot.parse(invalid), throwsFormatException);
    }
    final idle = TrafficSnapshot.parse('1 2\n${dev("eth0", 0, 0)}');
    expect(idle.total, (rx: 0, tx: 0));
  });

  TrafficSnapshot sample(double t, int rx, int tx) =>
      TrafficSnapshot(uptime: t, interfaces: {'eth0': (rx: rx, tx: tx)});

  test('按服务器实际采样时间换算每秒速率，过短或中断的采样不显示速率', () {
    final first = sample(20, 10, 20);
    expect(first.rateSince(null), isNull);
    for (final time in [1.0, 20.0, 20.49, 35.01]) {
      expect(sample(time, 30, 40).rateSince(first), isNull);
    }
    expect(sample(20.5, 11, 24).rateSince(first), (rx: 2.0, tx: 8.0));
    expect(sample(22.5, 35, 25).rateSince(first), (rx: 10.0, tx: 2.0));
    expect(sample(35, 10, 20).rateSince(first), (rx: 0.0, tx: 0.0));
  });

  test('网卡替换或单一计数器回退时不以合计差值估算速率', () {
    final first = TrafficSnapshot.parse(
      '20\n${dev("eth0", 10, 20)}\n${dev("eth1", 0, 0)}',
    );
    expect(sample(21, 50, 60).rateSince(first), isNull);
    for (final next in [
      dev('eth0', 9, 30),
      dev('eth0', 10, 19),
      dev('eth2', 50, 60),
    ]) {
      final now = TrafficSnapshot.parse('21\n$next\n${dev("eth1", 100, 100)}');
      expect(now.rateSince(first), isNull);
    }
  });

  test('二进制单位与显示精度', () {
    expect(formatTrafficBytes(0), '0 B');
    expect(formatTrafficBytes(10), '10 B');
    expect(formatTrafficBytes(100), '100 B');
    expect(formatTrafficBytes(1023), '1023 B');
    expect(formatTrafficBytes(1024), '1 KiB');
    expect(formatTrafficBytes(1.25 * 1024 * 1024), '1.25 MiB');
    expect(formatTrafficBytes(1 << 40), '1 TiB');
  });
}
