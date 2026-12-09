/// 概览页「系统负载」面板的采样与解析。
///
/// 采样在目标主机上执行一条命令，输出用 `@@段名@@` 分隔：
///
///  - `LOAD`：`/proc/loadavg`，1 / 5 / 15 分钟负载和运行队列；
///  - `CORES`：`nproc`，CPU 核心数，用于把负载换算成占用比例；
///  - `END`：结束标记，缺失说明输出被截断。
///
/// 只做纯解析，不依赖 Flutter，便于单独测试。
library;

/// 在目标主机上执行的负载采样命令。
const loadProbeCommand = '''
echo "@@LOAD@@"
cat /proc/loadavg 2>/dev/null
echo "@@CORES@@"
nproc 2>/dev/null || grep -c ^processor /proc/cpuinfo 2>/dev/null
echo "@@END@@"
''';

/// 一次负载采样。
class LoadSample {
  const LoadSample({
    this.one = 0,
    this.five = 0,
    this.fifteen = 0,
    this.running = 0,
    this.total = 0,
    this.cores = 0,
    this.available = false,
    this.note = '',
  });

  /// 1 / 5 / 15 分钟平均负载。
  final double one;
  final double five;
  final double fifteen;

  /// 运行队列中的进程数与总进程数（`/proc/loadavg` 的 `1/234`）。
  final int running;
  final int total;

  /// CPU 核心数；0 表示未知，此时不显示占用比例。
  final int cores;

  /// 是否成功读到 `/proc/loadavg`。
  final bool available;

  /// 采样失败或输出不完整时的说明。
  final String note;

  /// 1 分钟负载相对核心数的占用比例，可能大于 1（过载）。
  double get ratio => cores > 0 ? one / cores : one;

  /// 按 [cores] 换算出的占用比例。
  double utilization(double load) => cores > 0 ? load / cores : load;
}

/// 解析 [loadProbeCommand] 的输出。
LoadSample parseLoadSample(String raw) {
  final sections = <String, StringBuffer>{};
  String? current;
  for (final line in raw.split('\n')) {
    final marker = RegExp(r'^@@(\w+)@@\s*$').firstMatch(line);
    if (marker != null) {
      current = marker.group(1);
      sections.putIfAbsent(current!, StringBuffer.new);
      continue;
    }
    if (current != null) sections[current]!.writeln(line);
  }

  final notes = <String>[];
  if (!raw.contains('@@END@@')) {
    notes.add('采样输出被截断，负载数据可能不完整。');
  }

  final loadLine = (sections['LOAD']?.toString() ?? '')
      .split('\n')
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  if (loadLine.isEmpty) {
    notes.add('没有读到 /proc/loadavg，无法显示系统负载。');
    return LoadSample(note: notes.join(' '));
  }

  final fields = loadLine.split(RegExp(r'\s+'));
  final queue = fields.length > 3 ? fields[3].split('/') : const <String>[];
  final cores = int.tryParse(
    (sections['CORES']?.toString() ?? '')
        .split('\n')
        .map((line) => line.trim())
        .firstWhere((line) => line.isNotEmpty, orElse: () => ''),
  );

  return LoadSample(
    one: double.tryParse(fields.isNotEmpty ? fields[0] : '') ?? 0,
    five: double.tryParse(fields.length > 1 ? fields[1] : '') ?? 0,
    fifteen: double.tryParse(fields.length > 2 ? fields[2] : '') ?? 0,
    running: int.tryParse(queue.isNotEmpty ? queue[0] : '') ?? 0,
    total: int.tryParse(queue.length > 1 ? queue[1] : '') ?? 0,
    cores: cores != null && cores > 0 ? cores : 0,
    available: true,
    note: notes.join(' '),
  );
}

/// 负载数值的显示文本，例如 `0.18`。
String formatLoad(double value) => value.toStringAsFixed(2);

/// 负载占用的显示文本，例如 `12%`；核心数未知时返回 `—`。
String formatLoadPercent(double value, int cores) {
  if (cores <= 0) return '—';
  final percent = (value / cores * 100).round();
  return '$percent%';
}
