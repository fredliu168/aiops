import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/load_monitor.dart';

String _probe({
  String load = '0.96 0.48 0.24 1/234 5678',
  String cores = '8',
  bool end = true,
}) =>
    '''
@@LOAD@@
$load
@@CORES@@
$cores
${end ? '@@END@@' : ''}
''';

void main() {
  test('GPU 采样支持统一内存、独立显存和缺失值', () {
    final sample = parseLoadSample(
      _probe().replaceFirst('@@END@@', '''@@GPU@@
0, NVIDIA GB10, 0, 41, 9.95, [N/A], [N/A]
1, NVIDIA A100, 87, 55, N/A, 3000, 40960
bad output
@@END@@'''),
    );
    expect(sample.gpus, hasLength(2));
    expect(sample.gpus.first.utilization, 0);
    expect(sample.gpus.first.total, isNull);
    expect(sample.gpus.first.watts, 9.95);
    expect(sample.gpus.last.used, 3000);
    expect(sample.gpus.last.watts, isNull);
    expect(parseLoadSample(_probe()).gpus, isEmpty);
  });
  test('解析 /proc/loadavg 与核心数', () {
    final sample = parseLoadSample(_probe());
    expect(sample.available, isTrue);
    expect(sample.one, 0.96);
    expect(sample.five, 0.48);
    expect(sample.fifteen, 0.24);
    expect(sample.running, 1);
    expect(sample.total, 234);
    expect(sample.cores, 8);
    expect(sample.ratio, closeTo(0.12, 1e-9));
    expect(sample.note, isEmpty);
  });

  test('核心数未知时不换算占用比例', () {
    final sample = parseLoadSample(_probe(cores: ''));
    expect(sample.available, isTrue);
    expect(sample.cores, 0);
    expect(sample.utilization(2), 2);
    expect(formatLoadPercent(2, 0), '—');
  });

  test('缺少 /proc/loadavg 时给出说明', () {
    final sample = parseLoadSample('@@LOAD@@\n@@CORES@@\n8\n@@END@@\n');
    expect(sample.available, isFalse);
    expect(sample.note, contains('/proc/loadavg'));
  });

  test('缺少结束标记时提示输出被截断', () {
    final sample = parseLoadSample(_probe(end: false));
    expect(sample.available, isTrue);
    expect(sample.note, contains('截断'));
  });

  test('格式化负载和占用比例', () {
    expect(formatLoad(0.9612), '0.96');
    expect(formatLoad(12), '12.00');
    expect(formatLoadPercent(8, 8), '100%');
    expect(formatLoadPercent(12, 8), '150%');
    expect(formatLoadPercent(0.48, 8), '6%');
  });
}
