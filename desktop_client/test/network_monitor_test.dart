import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/network_monitor.dart';

const _procNetDev = '''
Inter-|   Receive                                                |  Transmit
 face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
    lo: 4096 40 0 0 0 0 0 0 4096 40 0 0 0 0 0 0
  eth0: 123456789 98765 0 0 0 0 0 0 987654321 54321 0 0 0 0 0 0
docker0: 100 2 0 0 0 0 0 0 200 4 0 0 0 0 0 0
br-ab12cd: 7 1 0 0 0 0 0 0 8 1 0 0 0 0 0 0
  br0: 11 2 0 0 0 0 0 0 12 2 0 0 0 0 0 0
''';

const _sockets = '''
Netid State  Recv-Q Send-Q  Local Address:Port    Peer Address:Port  Process
tcp   ESTAB  0      0       10.0.0.5:22           10.0.0.9:51514     users:(("sshd",pid=1000,fd=4))
\t cubic wscale:7,7 rto:204 rtt:0.5/0.2 mss:1448 bytes_sent:2986 bytes_received:1038 segs_out:24 segs_in:22
tcp   ESTAB  0      0       10.0.0.5:443          10.0.0.9:51520     users:(("nginx",pid=2000,fd=9),("nginx",pid=2001,fd=9))
\t cubic bytes_sent:100000 bytes_received:200000 segs_out:900 segs_in:800
tcp   ESTAB  0      0       10.0.0.5:2200         10.0.0.9:40000     users:(("sshd",pid=1000,fd=5))
\t cubic bytes_sent:2048 bytes_received:4096 segs_out:11 segs_in:12
tcp   ESTAB  0      0       10.0.0.5:9000         10.0.0.9:41000
\t cubic bytes_sent:5000 bytes_received:7000 segs_out:50 segs_in:60
''';

const _processTable = '''
    1 root     systemd               86400
 1000 root     sshd                 3600
 2000 www-data nginx                1200
 2001 www-data nginx                1200
''';

String _sample({
  String sockets = _sockets,
  String env = 'systemd',
  String user = 'root',
  String ps = _processTable,
  String psrc = '0',
  String ssrc = '0',
  bool end = true,
}) =>
    '''
@@DEV@@
$_procNetDev
@@ENV@@
$env
@@USER@@
$user
@@PS@@
$ps
@@PSRC@@
$psrc
@@SS@@
$sockets
@@SSRC@@
$ssrc
${end ? '@@END@@' : ''}
''';

void main() {
  test('接口累计值排除回环、容器与隧道接口', () {
    expect(isVirtualInterface('lo'), isTrue);
    expect(isVirtualInterface('docker0'), isTrue);
    expect(isVirtualInterface('veth1234'), isTrue);
    expect(isVirtualInterface('br-ab12cd'), isTrue);
    expect(isVirtualInterface('tun0'), isTrue);
    expect(isVirtualInterface('eth0'), isFalse);
    expect(isVirtualInterface('enp0s3'), isFalse);
    expect(isVirtualInterface('br0'), isFalse);

    final counters = parseInterfaceCounters(_procNetDev);
    expect(counters.receivedBytes, 123456789 + 11);
    expect(counters.receivedPackets, 98765 + 2);
    expect(counters.sentBytes, 987654321 + 12);
    expect(counters.sentPackets, 54321 + 2);
  });

  test('解析 ps 输出得到账号、进程名和运行秒数', () {
    final table = parseProcessTable(_processTable);
    expect(table[1000]?.user, 'root');
    expect(table[1000]?.name, 'sshd');
    expect(table[1000]?.startedSeconds, 3600);
    expect(table[2001]?.name, 'nginx');
    // 缺少 etimes 列的旧格式仍然可解析。
    final legacy = parseProcessTable(' 1000 root sshd\n');
    expect(legacy[1000]?.name, 'sshd');
    expect(legacy[1000]?.startedSeconds, -1);
  });

  test('按进程汇总 ss 的连接累计值，无法归属的连接单独成行', () {
    final rows = parseSocketTraffic(_sockets);
    final sshd = rows.firstWhere((row) => row.pid == 1000);
    expect(sshd.sentBytes, 2986 + 2048);
    expect(sshd.receivedBytes, 1038 + 4096);
    expect(sshd.sentPackets, 24 + 11);
    expect(sshd.receivedPackets, 22 + 12);

    final nginx = rows.firstWhere((row) => row.pid == 2000);
    expect(nginx.sentBytes, 100000);
    expect(nginx.receivedPackets, 800);
    // 共享同一个 socket 的其它进程不再重复计数。
    expect(rows.where((row) => row.pid == 2001), isEmpty);

    final unattributed = rows.firstWhere((row) => row.pid == 0);
    expect(unattributed.name, '未归属连接');
    expect(unattributed.sentBytes, 5000);
    expect(unattributed.receivedBytes, 7000);
    expect(rows.length, 3);
  });

  test('完整采样输出补充进程名与账号，并识别容器环境', () {
    final reading = parseNetworkReading(
      _sample(env: 'node\ndockerenv', user: 'node'),
    );
    expect(reading.container, isTrue);
    expect(reading.operator, 'node');
    expect(reading.socketToolAvailable, isTrue);
    expect(reading.processToolAvailable, isTrue);
    expect(reading.truncated, isFalse);
    final nginx = reading.processes.firstWhere((row) => row.pid == 2000);
    expect(nginx.name, 'nginx');
    expect(nginx.user, 'www-data');
    expect(nginx.startedSeconds, 1200);
    final unattributed = reading.processes.firstWhere((row) => row.pid == 0);
    expect(unattributed.user, isEmpty);
  });

  test('缺少 ss 命令时给出安装说明', () {
    final reading = parseNetworkReading(
      _sample(sockets: 'sh: 1: ss: not found', ssrc: '127'),
    );
    expect(reading.socketToolAvailable, isFalse);
    expect(reading.note, contains('iproute2'));
    expect(reading.processes, isEmpty);
  });

  test('ss 的 netlink / 权限失败不再被当成没有连接', () {
    final reading = parseNetworkReading(
      _sample(
        sockets: 'Cannot open netlink socket: Operation not permitted',
        ssrc: '1',
      ),
    );
    expect(reading.socketToolAvailable, isFalse);
    expect(reading.note, contains('netlink'));
  });

  test('缺少 ps 时只影响进程名与账号', () {
    final reading = parseNetworkReading(
      _sample(ps: 'sh: 1: ps: not found', psrc: '127'),
    );
    expect(reading.processToolAvailable, isFalse);
    expect(reading.socketToolAvailable, isTrue);
    expect(reading.note, contains('procps'));
    expect(reading.processes.firstWhere((row) => row.pid == 1000).name, 'sshd');
    expect(
      reading.processes.firstWhere((row) => row.pid == 1000).user,
      isEmpty,
    );
  });

  test('缺少结束标记时提示输出被截断', () {
    final reading = parseNetworkReading(_sample(end: false));
    expect(reading.truncated, isTrue);
    expect(reading.note, contains('截断'));
  });

  test('进程累计值单调递增并换算出实时速率', () {
    final tracker = ProcessTrafficTracker();
    final first = tracker.update([
      const ProcessTraffic(
        pid: 1000,
        name: 'sshd',
        user: 'root',
        sentBytes: 1000,
        receivedBytes: 500,
        sentPackets: 10,
        receivedPackets: 8,
        startedSeconds: 100,
      ),
    ], 0);
    expect(first.single.sentBytes, 1000);
    expect(first.single.sendRate, 0);

    final second = tracker.update([
      const ProcessTraffic(
        pid: 1000,
        name: 'sshd',
        user: 'root',
        sentBytes: 1500,
        receivedBytes: 900,
        sentPackets: 15,
        receivedPackets: 14,
        startedSeconds: 102,
      ),
    ], 2);
    expect(second.single.sentBytes, 1500);
    expect(second.single.sendRate, 250);
    expect(second.single.receiveRate, 200);

    // 连接关闭后活动连接计数变小，累计值不回退，速率归零。
    final third = tracker.update([
      const ProcessTraffic(
        pid: 1000,
        name: 'sshd',
        user: 'root',
        sentBytes: 200,
        receivedBytes: 100,
        sentPackets: 2,
        receivedPackets: 1,
        startedSeconds: 104,
      ),
    ], 2);
    expect(third.single.sentBytes, 1500);
    expect(third.single.receivedBytes, 900);
    expect(third.single.sendRate, 0);
  });

  test('PID 复用（运行秒数变小）后重新累计', () {
    final tracker = ProcessTrafficTracker();
    tracker.update([
      const ProcessTraffic(
        pid: 2000,
        name: 'nginx',
        user: 'www-data',
        sentBytes: 900000,
        startedSeconds: 4000,
      ),
    ], 1);
    final reused = tracker.update([
      const ProcessTraffic(
        pid: 2000,
        name: 'nginx',
        user: 'www-data',
        sentBytes: 100,
        startedSeconds: 2,
      ),
    ], 1);
    expect(reused.single.sentBytes, 100);
    expect(reused.single.user, 'www-data');
  });

  test('进程名变化后重新累计', () {
    final tracker = ProcessTrafficTracker();
    tracker.update([
      const ProcessTraffic(pid: 3000, name: 'node', sentBytes: 5000),
    ], 1);
    final renamed = tracker.update([
      const ProcessTraffic(pid: 3000, name: 'python3', sentBytes: 42),
    ], 1);
    expect(renamed.single.name, 'python3');
    expect(renamed.single.sentBytes, 42);
  });

  test('支持按列排序，默认发送量从大到小', () {
    final rows = [
      const ProcessTraffic(
        pid: 2,
        name: 'b',
        user: 'root',
        sentBytes: 10,
        receivedBytes: 90,
        receiveRate: 5,
      ),
      const ProcessTraffic(
        pid: 1,
        name: 'a',
        user: 'www',
        sentBytes: 50,
        receivedBytes: 20,
        receiveRate: 1,
      ),
    ];
    expect(sortProcessTraffic(rows).map((row) => row.pid), [1, 2]);
    expect(
      sortProcessTraffic(
        rows,
        column: ProcessColumn.receivedBytes,
      ).map((row) => row.pid),
      [2, 1],
    );
    expect(
      sortProcessTraffic(
        rows,
        column: ProcessColumn.name,
      ).map((row) => row.pid),
      [2, 1],
    );
    expect(
      sortProcessTraffic(
        rows,
        column: ProcessColumn.name,
        ascending: true,
      ).map((row) => row.pid),
      [1, 2],
    );
  });

  test('格式化字节数、速率和整数', () {
    expect(formatBytes(0), '0 B');
    expect(formatBytes(999), '999 B');
    expect(formatBytes(1024), '1.0 KB');
    expect(formatBytes(102400), '100 KB');
    expect(formatRate(0), '0 B/s');
    expect(formatRate(1024), '1.0 KB/s');
    expect(formatCount(136254997), '136,254,997');
    expect(formatCount(-0.4), '0');
  });

  test('退出码与标记同处一行时仍能识别 ss / ps 段', () {
    // 真实探针用 echo "@@SSRC@@$ss_rc"，标记与退出码在同一行；
    // 早期夹具把退出码写在下一行，掩盖了这个解析缺陷。
    const raw = """
@@DEV@@
  eth0: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0
@@ENV@@
tini
dockerenv
@@USER@@
root
@@PS@@
     1 root xingxun-aiops 10
@@PSRC@@0
@@SS@@
Netid State Recv-Q Send-Q Local Address:Port Peer Address:PortProcess
@@SSRC@@0
@@END@@
""";
    final reading = parseNetworkReading(raw);
    expect(reading.socketToolAvailable, isTrue);
    expect(reading.processToolAvailable, isTrue);
    expect(reading.note, isNot(contains('iproute2')));
    expect(reading.note, isNot(contains('未安装 ss')));
    expect(reading.container, isTrue);
  });

  test('识别宿主机 PID 命名空间（--pid=host）并兼容缺少该段的老服务端', () {
    expect(parseNetworkReading('@@HOSTNS@@\nhost\n@@END@@\n').hostNamespaces, isTrue);
    expect(
      parseNetworkReading('@@HOSTNS@@\nprivate\n@@END@@\n').hostNamespaces,
      isFalse,
    );
    // 老服务端不返回 @@HOSTNS@@：保持 false，仍提示需要放命名空间。
    expect(parseNetworkReading('@@SS@@\n@@END@@\n').hostNamespaces, isFalse);
  });
}
