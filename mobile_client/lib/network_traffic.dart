/// 以服务器的启动时长为时间基准，不受手机时间或网络往返延迟影响。
const String trafficCommand = 'cat /proc/uptime /proc/net/dev';

typedef TrafficBytes = ({int rx, int tx});
typedef TrafficRate = ({double rx, double tx});

final _whitespace = RegExp(r'\s+');
// 与桌面端 network_monitor.dart 的汇总口径一致，保留 br0 一类网桥。
final _virtual = RegExp(
  r'^(lo$|veth|docker|virbr|cni|flannel|lxc|kube|tap|tun|utun|wg|zt|br-)',
);

class TrafficSnapshot {
  TrafficSnapshot({
    required this.uptime,
    required Map<String, TrafficBytes> interfaces,
  }) : interfaces = Map.unmodifiable(interfaces);

  final double uptime;
  final Map<String, TrafficBytes> interfaces;

  factory TrafficSnapshot.parse(String stdout) {
    final lines = stdout.trim().split('\n');
    final uptime = double.tryParse(lines.first.split(_whitespace).first);
    if (uptime == null || !uptime.isFinite || uptime < 0) {
      throw const FormatException('无法读取服务器运行时间');
    }

    final interfaces = <String, TrafficBytes>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon < 1) continue;
      final name = line.substring(0, colon).trim();
      if (name.isEmpty || _virtual.hasMatch(name)) continue;
      final fields = line.substring(colon + 1).trim().split(_whitespace);
      if (fields.length < 10) continue;
      final rx = int.tryParse(fields[0], radix: 10);
      final tx = int.tryParse(fields[8], radix: 10);
      if (rx == null || tx == null || rx < 0 || tx < 0) continue;
      interfaces[name] = (rx: rx, tx: tx);
    }
    if (interfaces.isEmpty) {
      throw const FormatException('未读取到可统计的网卡');
    }
    return TrafficSnapshot(uptime: uptime, interfaces: interfaces);
  }

  TrafficBytes get total {
    int rx = 0, tx = 0;
    for (final value in interfaces.values) {
      rx += value.rx;
      tx += value.tx;
    }
    return (rx: rx, tx: tx);
  }

  /// 任一网卡重置或增减时重新建立基准，避免其他网卡的增长掩盖回退。
  TrafficRate? rateSince(TrafficSnapshot? previous) {
    if (previous == null ||
        interfaces.isEmpty ||
        previous.interfaces.length != interfaces.length) {
      return null;
    }
    final elapsed = uptime - previous.uptime;
    if (!elapsed.isFinite || elapsed < 0.5 || elapsed > 15) return null;
    int rx = 0, tx = 0;
    for (final entry in interfaces.entries) {
      final before = previous.interfaces[entry.key];
      final now = entry.value;
      if (before == null || now.rx < before.rx || now.tx < before.tx) {
        return null;
      }
      rx += now.rx - before.rx;
      tx += now.tx - before.tx;
    }
    return (rx: rx / elapsed, tx: tx / elapsed);
  }
}

String formatTrafficBytes(num bytes) {
  if (!bytes.isFinite || bytes < 0) return '—';
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'];
  var value = bytes.toDouble();
  var index = 0;
  while (value >= 1023.5 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  final digits = value < 10
      ? 2
      : value < 100
      ? 1
      : 0;
  var number = value.toStringAsFixed(digits);
  if (digits > 0) number = number.replaceFirst(RegExp(r'\.?0+$'), '');
  return '$number ${units[index]}';
}
