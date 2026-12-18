import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

String _probe({int step = 0, bool ssAvailable = true}) {
  return '''
@@DEV@@
Inter-|   Receive                                                |  Transmit
 face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
    lo: 4096 40 0 0 0 0 0 0 4096 40 0 0 0 0 0 0
  eth0: ${123456789 + step * 9000000} ${98765 + step * 4000} 0 0 0 0 0 0 ${987654321 + step * 3000000} ${54321 + step * 2000} 0 0 0 0 0 0
@@ENV@@
systemd
@@USER@@
root
@@PS@@
    1 root     systemd               86400
 1000 root     sshd                 3600
 2000 www-data nginx                1200
@@PSRC@@
0
@@SS@@
${ssAvailable ? '''
Netid State  Recv-Q Send-Q  Local Address:Port    Peer Address:Port  Process
tcp   ESTAB  0      0       10.0.0.5:22           10.0.0.9:51514     users:(("sshd",pid=1000,fd=4))
\t cubic bytes_sent:${2986 + step * 45000} bytes_received:${1038 + step * 3000} segs_out:24 segs_in:22
tcp   ESTAB  0      0       10.0.0.5:443          10.0.0.9:51520     users:(("nginx",pid=2000,fd=9))
\t cubic bytes_sent:${100000 + step * 5200000} bytes_received:${200000 + step * 8000000} segs_out:900 segs_in:800
tcp   ESTAB  0      0       10.0.0.5:9000         10.0.0.9:41000
\t cubic bytes_sent:${5000 + step * 300000} bytes_received:${7000 + step * 240000} segs_out:50 segs_in:60''' : 'sh: 1: ss: not found'}
@@SSRC@@
${ssAvailable ? '0' : '127'}
@@END@@
''';
}

const _loadProbe = '''
@@LOAD@@
0.96 0.48 0.24 1/234 5678
@@CORES@@
8
@@END@@
''';

class OverviewApi extends Fake implements ServerApi {
  OverviewApi({this.stdout, this.growing = false, this.load = _loadProbe});

  final String load;

  /// 固定返回的探针输出；为 null 时按 [growing] 递增生成。
  final String? stdout;
  final bool growing;
  final calls = <Map<String, Object?>>[];
  int _step = 0;

  @override
  Future<bool> checkHealth() async => true;

  @override
  void close() {}

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    calls.add(operation);
    return switch (operation['op']) {
      'serverstatus' => <String, dynamic>{
        'host': 'demo-host',
        'kernel': '6.1.0',
        'uptime': 7200,
        'load': ['0.12', '0.05', '0.02'],
        'memory': 2 * 1024 * 1024 * 1024,
        'available': 1024 * 1024 * 1024,
        'disk': 100 * 1024 * 1024 * 1024,
        'diskUsed': 30 * 1024 * 1024 * 1024,
      },
      'shell' => <String, dynamic>{
        'stdout': '${operation['command'] ?? ''}'.contains('loadavg')
            ? load
            : growing
            ? _probe(step: _step++)
            : (stdout ?? _probe()),
        'stderr': '',
        'code': 0,
        'timed_out': false,
        'cwd': '/root',
      },
      _ => throw StateError('Unexpected operation $operation'),
    };
  }
}

Future<void> openOverview(WidgetTester tester, ServerApi api) async {
  tester.view.physicalSize = const Size(1440, 1500);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  const profile = ServerProfile(
    id: 'test',
    name: '测试服务器',
    origin: 'http://localhost',
    rememberSecret: true,
  );
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(
    MaterialApp(home: DesktopHome(createApi: (_, _) => api)),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('点击连接管理'));
  for (var i = 0; i < 3; i++) {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }
  await tester.tap(find.text('Monitor'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  testWidgets('Monitor 显示 GB10 实时指标并省略不可用的显存值', (tester) async {
    final api = OverviewApi(
      load: _loadProbe.replaceFirst('@@END@@', '''@@GPU@@
0, NVIDIA GB10, 37, 41, 9.90, [N/A], [N/A]
@@END@@'''),
    );
    await openOverview(tester, api);
    expect(find.textContaining('NVIDIA GB10'), findsOneWidget);
    expect(find.textContaining('37%'), findsWidgets);
    expect(find.text('41 °C'), findsOneWidget);
    expect(find.text('9.9 W'), findsOneWidget);
    expect(find.textContaining('[N/A]'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('概览页网络卡片按进程显示上传下载数量', (tester) async {
    final api = OverviewApi();
    await openOverview(tester, api);

    expect(find.text('网络传输'), findsOneWidget);
    expect(find.text('按进程统计上传与下载'), findsOneWidget);
    expect(find.text('nginx'), findsOneWidget);
    expect(find.text('sshd'), findsOneWidget);
    expect(find.text('未归属连接'), findsOneWidget);
    expect(find.text('www-data'), findsOneWidget);
    expect(find.textContaining('统计口径'), findsOneWidget);

    // 默认按发送字节数从大到小：nginx ≥ 未归属连接 ≥ sshd。
    double top(String name) => tester.getTopLeft(find.text(name)).dy;
    expect(top('nginx'), lessThan(top('未归属连接')));
    expect(top('未归属连接'), lessThan(top('sshd')));

    // 点击「发送」表头切换为升序。
    await tester.tap(find.text('发送'));
    await tester.pump();
    expect(top('sshd'), lessThan(top('未归属连接')));
    expect(top('未归属连接'), lessThan(top('nginx')));

    // 点击「接收」表头改为按接收量从大到小。
    await tester.tap(find.text('接收'));
    await tester.pump();
    expect(top('nginx'), lessThan(top('未归属连接')));
    expect(top('未归属连接'), lessThan(top('sshd')));

    expect(api.calls.where((call) => call['op'] == 'shell'), isNotEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('后续采样会把新增流量累计到进程行', (tester) async {
    await openOverview(tester, OverviewApi(growing: true));
    // 第一次采样：nginx 发送 100,000 字节。
    expect(find.text('97.7 KB'), findsOneWidget);

    // 3 秒后自动再采样一次，流量增长后应更新为新的累计值。
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('97.7 KB'), findsNothing);
    expect(find.text('5.1 MB'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('概览页系统负载用进度条和趋势图展示', (tester) async {
    await openOverview(tester, OverviewApi());

    expect(find.text('系统负载'), findsOneWidget);
    expect(find.text('核心 8'), findsOneWidget);
    expect(find.text('运行队列 1/234'), findsOneWidget);
    expect(find.text('1 分钟'), findsOneWidget);
    expect(find.text('0.96'), findsOneWidget);
    expect(find.text('0.48'), findsOneWidget);
    expect(find.text('0.24'), findsOneWidget);
    // 占用比例按 8 核算：12% / 6% / 3%。
    expect(find.text('12%'), findsOneWidget);
    expect(find.text('6%'), findsOneWidget);
    expect(find.text('3%'), findsOneWidget);
    expect(find.text('最近 200 秒趋势'), findsOneWidget);
    // 负载远低于 8 核时按数据缩放，上限只作为说明文字。
    expect(find.text('8 核上限'), findsOneWidget);
    // 三条负载进度条，外加「资源使用」的内存 / 磁盘进度条。
    expect(find.byType(LinearProgressIndicator), findsAtLeastNWidgets(3));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('缺少 ss 命令时在概览页给出说明', (tester) async {
    await openOverview(tester, OverviewApi(stdout: _probe(ssAvailable: false)));
    expect(find.text('网络传输'), findsOneWidget);
    expect(find.textContaining('iproute2'), findsWidgets);
    expect(find.text('暂无可用的进程流量数据'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
