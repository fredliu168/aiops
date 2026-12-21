import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/api.dart';
import 'package:xingxun_mobile/main.dart';
import 'package:xingxun_mobile/network_traffic.dart';

class _TrafficApi extends Fake implements ServerApi {
  int samples = 0;
  bool offline = false;
  bool secondInterface = false;

  @override
  Future<dynamic> call(Map<String, Object?> operation) async {
    if (operation['op'] == 'serverstatus') return sampleHost;
    expect(operation, {'op': 'shell', 'command': trafficCommand});
    samples++;
    if (offline) throw StateError('Network unavailable');
    final seconds = samples * 3;
    String device(String name, int rx, int tx) =>
        '$name: ${rx * seconds * 1024} 1 0 0 0 0 0 0 ${tx * seconds * 1024} 1 0 0 0 0 0 0';
    return {
      'code': 0,
      'stdout': [
        '$seconds.00 0.00',
        device('eth0', 1, 2),
        if (secondInterface) device('eth1', 3, 4),
      ].join('\n'),
    };
  }
}

void main() {
  Future<void> show(
    WidgetTester tester,
    _TrafficApi api, {
    bool active = true,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Monitor(
            api: api,
            initial: sampleHost,
            docker: false,
            active: active,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> nextSample(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }

  testWidgets('首帧显示累计值，切换页面暂停采样，返回后重新测速', (tester) async {
    final api = _TrafficApi();
    await show(tester, api);
    expect(find.text('网络流量'), findsOneWidget);
    expect(find.text('累计 3 KiB'), findsOneWidget);
    expect(find.text('累计 6 KiB'), findsOneWidget);
    expect(find.textContaining('KiB/s'), findsNothing);
    await nextSample(tester);
    expect(find.text('1 KiB/s'), findsOneWidget);
    expect(find.text('2 KiB/s'), findsOneWidget);

    await show(tester, api, active: false);
    await tester.pump(const Duration(seconds: 12));
    expect(api.samples, 2);
    await show(tester, api);
    expect(api.samples, 3);
    expect(find.text('1 KiB/s'), findsNothing);
    await nextSample(tester);
    expect(find.text('1 KiB/s'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 6));
    expect(api.samples, 4);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(api.samples, 5);
    expect(find.text('1 KiB/s'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('采样失败不影响主机概览，恢复后继续显示速率', (tester) async {
    final api = _TrafficApi()..offline = true;
    await show(tester, api);
    expect(find.textContaining('流量暂不可用'), findsOneWidget);
    expect(find.text('edge-shanghai-01'), findsOneWidget);
    api.offline = false;
    await nextSample(tester);
    expect(find.textContaining('流量暂不可用'), findsNothing);
    await nextSample(tester);
    expect(find.text('2 KiB/s'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('小屏从全部网卡切换到指定网卡，累计值和速率对应同一接口', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = _TrafficApi()..secondInterface = true;
    await show(tester, api);
    await nextSample(tester);
    expect(find.text('4 KiB/s'), findsOneWidget);
    expect(find.text('累计 24 KiB'), findsOneWidget);
    await tester.tap(find.text('全部网卡'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('eth1'));
    await tester.pumpAndSettle();
    expect(find.text('3 KiB/s'), findsOneWidget);
    expect(find.text('累计 18 KiB'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
