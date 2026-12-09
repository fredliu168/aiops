/// 概览页「网络传输」面板的采样与解析逻辑。
///
/// 采样在目标主机上执行一条 Shell 命令，输出用 `@@段名@@` 分隔：
///
///  - `DEV`：`/proc/net/dev`，接口维度的累计字节数和包数；
///  - `ENV`：`/proc/1/comm`、容器标记；
///  - `USER`：`id -un`，采样账号；
///  - `PS` / `PSRC`：`ps -eo pid=,user=,comm=,etimes=` 及其退出码；
///  - `SS` / `SSRC`：`ss -t -u -n -p -i`（截断到 800 KB）及其退出码；
///  - `END`：结束标记，缺失说明输出被截断。
///
/// 这里只做纯解析和换算，不依赖 Flutter，便于单独测试。
library;

/// 在目标主机上执行的采样命令。
///
/// `ps` 与 `ss` 的退出码单独回报：整条命令的退出码取的是最后一条 `echo` 的
/// 状态，恒为 0，不能用它判断采样是否成功。
const networkProbeCommand = '''
echo "@@DEV@@"
cat /proc/net/dev 2>/dev/null
echo "@@ENV@@"
cat /proc/1/comm 2>/dev/null
if [ -e /.dockerenv ]; then echo "dockerenv"; fi
if [ -e /run/.containerenv ]; then echo "containerenv"; fi
echo "@@USER@@"
id -un 2>/dev/null
echo "@@PS@@"
ps -eo pid=,user=,comm=,etimes= 2>&1
echo "@@PSRC@@\$?"
echo "@@SS@@"
ss_out=\$(ss -t -u -n -p -i 2>&1)
ss_rc=\$?
printf '%s\\n' "\$ss_out" | head -c 800000
echo "@@SSRC@@\$ss_rc"
echo "@@HOSTNS@@"
__ppid=\$(sed 's/.*) //' /proc/\$\$/stat 2>/dev/null | awk '{print \$2}')
__pcomm=\$(cat /proc/\$__ppid/comm 2>/dev/null)
if [ -n "\$__pcomm" ] && [ "\$(cat /proc/1/comm 2>/dev/null)" != "\$__pcomm" ]; then echo "host"; else echo "private"; fi
echo "@@END@@"
''';

/// 是否是不参与「物理网卡合计」的虚拟接口。
///
/// 汇总时排除回环、容器 veth、Docker / libvirt / CNI 网桥和隧道接口，避免同
/// 一份流量在物理网卡和虚拟接口上被重复累加；`br0` 这类真实网桥不在排除范围。
bool isVirtualInterface(String name) =>
    name == 'lo' ||
    RegExp(r'^(veth|docker|virbr|cni|flannel|lxc|kube|tap|tun|utun|wg|zt)')
        .hasMatch(name) ||
    name.startsWith('br-');

/// 接口维度的累计计数，已排除回环和虚拟接口。
class InterfaceCounters {
  const InterfaceCounters({
    this.receivedBytes = 0,
    this.sentBytes = 0,
    this.receivedPackets = 0,
    this.sentPackets = 0,
  });

  final int receivedBytes;
  final int sentBytes;
  final int receivedPackets;
  final int sentPackets;

  InterfaceCounters operator +(InterfaceCounters other) => InterfaceCounters(
    receivedBytes: receivedBytes + other.receivedBytes,
    sentBytes: sentBytes + other.sentBytes,
    receivedPackets: receivedPackets + other.receivedPackets,
    sentPackets: sentPackets + other.sentPackets,
  );
}

/// 进程维度的流量。
///
/// [sentBytes] 等四个字段在 [ProcessTrafficTracker] 里被换算为“客户端开始
/// 采样以来的累计值”；直接来自 [parseSocketTraffic] 时表示当前活动连接的累计值。
class ProcessTraffic {
  const ProcessTraffic({
    required this.pid,
    required this.name,
    this.user = '',
    this.sentBytes = 0,
    this.receivedBytes = 0,
    this.sentPackets = 0,
    this.receivedPackets = 0,
    this.sendRate = 0,
    this.receiveRate = 0,
    this.startedSeconds = -1,
  });

  final int pid;
  final String name;
  final String user;
  final int sentBytes;
  final int receivedBytes;
  final int sentPackets;
  final int receivedPackets;
  final double sendRate;
  final double receiveRate;

  /// 进程已运行秒数（`ps -o etimes=`）；小于 0 表示未知。用于识别 PID 复用。
  final int startedSeconds;

  int get totalBytes => sentBytes + receivedBytes;
  double get totalRate => sendRate + receiveRate;
}

/// 一次完整采样的结果。
class NetworkReading {
  const NetworkReading({
    this.interfaces = const InterfaceCounters(),
    this.processes = const <ProcessTraffic>[],
    this.container = false,
    this.hostNamespaces = false,
    this.operator = '',
    this.note = '',
    this.socketToolAvailable = true,
    this.processToolAvailable = true,
    this.truncated = false,
  });

  /// 物理网卡合计（来自 `/proc/net/dev`）。
  final InterfaceCounters interfaces;

  /// 进程维度累计值（来自 `ss`，未经会话累计换算）。
  final List<ProcessTraffic> processes;

  /// 服务是否运行在容器网络命名空间内。
  final bool container;

  /// 服务是否已放开命名空间（`--network=host --pid=host`）。
  ///
  /// 判据：PID 1 不是本服务自身，说明进程处在宿主 PID 命名空间；
  /// 老服务端不返回 `@@HOSTNS@@` 时按 false 处理，即保持原来的提示。
  final bool hostNamespaces;

  /// 采样时的登录账号。
  final String operator;

  /// 采样失败或不完整时的说明；为空表示数据完整。
  final String note;

  /// 是否成功执行了 `ss`。
  final bool socketToolAvailable;

  /// 是否成功执行了 `ps`。
  final bool processToolAvailable;

  /// 输出是否在 `@@END@@` 之前被截断。
  final bool truncated;
}

/// 进程统计列，用于 [sortProcessTraffic]。
abstract final class ProcessColumn {
  static const name = 0;
  static const user = 1;
  static const pid = 2;
  static const sentBytes = 3;
  static const receivedBytes = 4;
  static const sentPackets = 5;
  static const receivedPackets = 6;
  static const sendRate = 7;
  static const receiveRate = 8;
}

/// 按指定列排序进程统计行，默认按发送字节数从大到小。
List<ProcessTraffic> sortProcessTraffic(
  List<ProcessTraffic> rows, {
  int column = ProcessColumn.sentBytes,
  bool ascending = false,
}) {
  double value(ProcessTraffic row) => switch (column) {
    ProcessColumn.name || ProcessColumn.user => 0,
    ProcessColumn.pid => row.pid.toDouble(),
    ProcessColumn.receivedBytes => row.receivedBytes.toDouble(),
    ProcessColumn.sentPackets => row.sentPackets.toDouble(),
    ProcessColumn.receivedPackets => row.receivedPackets.toDouble(),
    ProcessColumn.receiveRate => row.receiveRate,
    ProcessColumn.sendRate => row.sendRate,
    _ => row.sentBytes.toDouble(),
  };
  final sorted = [...rows];
  sorted.sort((a, b) {
    if (column == ProcessColumn.name || column == ProcessColumn.user) {
      final left = column == ProcessColumn.name ? a.name : a.user;
      final right = column == ProcessColumn.name ? b.name : b.user;
      final result = left.toLowerCase().compareTo(right.toLowerCase());
      return ascending ? result : -result;
    }
    final result = value(a).compareTo(value(b));
    if (result != 0) return ascending ? result : -result;
    return a.pid.compareTo(b.pid);
  });
  return sorted;
}

/// 解析 `/proc/net/dev`，汇总物理网卡的收发字节数和包数。
InterfaceCounters parseInterfaceCounters(String raw) {
  var total = const InterfaceCounters();
  for (final line in raw.split('\n')) {
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    final name = line.substring(0, colon).trim();
    if (name.isEmpty || isVirtualInterface(name)) continue;
    final fields = line
        .substring(colon + 1)
        .trim()
        .split(_whitespace)
        .where((field) => field.isNotEmpty)
        .toList();
    if (fields.length < 10) continue;
    total =
        total +
        InterfaceCounters(
          receivedBytes: int.tryParse(fields[0]) ?? 0,
          receivedPackets: int.tryParse(fields[1]) ?? 0,
          sentBytes: int.tryParse(fields[8]) ?? 0,
          sentPackets: int.tryParse(fields[9]) ?? 0,
        );
  }
  return total;
}

/// 解析 `ps -eo pid=,user=,comm=,etimes=`，返回 PID 到「账号 + 进程名 + 运行秒数」。
Map<int, ({String user, String name, int startedSeconds})> parseProcessTable(
  String raw,
) {
  final table = <int, ({String user, String name, int startedSeconds})>{};
  for (final line in raw.split('\n')) {
    // 第 4 列（etimes）在部分平台的 ps 上不可用，允许缺省。
    final match =
        _processRowWithTime.firstMatch(line) ?? _processRow.firstMatch(line);
    if (match == null) continue;
    final pid = int.tryParse(match.group(1)!);
    if (pid == null) continue;
    final seconds = match.groupCount >= 4
        ? int.tryParse(match.group(4) ?? '')
        : null;
    table[pid] = (
      user: match.group(2) ?? '',
      name: match.group(3)?.trim() ?? '',
      startedSeconds: seconds ?? -1,
    );
  }
  return table;
}

/// 解析 `ss -t -u -n -p -i`，按进程汇总活动连接的累计值。
///
/// 无法归属到进程的连接会汇总为 PID 0，进程名为「未归属连接」；多个进程共享
/// 同一个 socket（SO_REUSEPORT）时只计到 `users:` 中的第一个进程。
List<ProcessTraffic> parseSocketTraffic(String raw) {
  final totals = <int, _SocketTotal>{};
  int? pid;
  var name = '';
  var sent = 0, received = 0, sentPackets = 0, receivedPackets = 0;

  void flush() {
    if (sent == 0 &&
        received == 0 &&
        sentPackets == 0 &&
        receivedPackets == 0) {
      return;
    }
    final total = totals.putIfAbsent(pid ?? 0, () => _SocketTotal(pid, name));
    total
      ..sentBytes += sent
      ..receivedBytes += received
      ..sentPackets += sentPackets
      ..receivedPackets += receivedPackets;
    if (total.name.isEmpty && name.isNotEmpty) total.name = name;
  }

  for (final line in raw.split('\n')) {
    if (line.trim().isEmpty) continue;
    if (line.startsWith(' ') || line.startsWith('\t')) {
      // -i 输出的连接详情行：bytes_sent:123 bytes_received:456 segs_out:7 ...
      for (final token in line.trim().split(_whitespace)) {
        final colon = token.indexOf(':');
        if (colon <= 0) continue;
        final key = token.substring(0, colon);
        final value = int.tryParse(token.substring(colon + 1).split('/').first);
        if (value == null) continue;
        switch (key) {
          case 'bytes_sent':
            sent = sent > value ? sent : value;
          case 'bytes_received':
            received = received > value ? received : value;
          case 'segs_out':
            sentPackets = sentPackets > value ? sentPackets : value;
          case 'segs_in':
            receivedPackets = receivedPackets > value ? receivedPackets : value;
        }
      }
      continue;
    }
    flush();
    pid = null;
    name = '';
    sent = 0;
    received = 0;
    sentPackets = 0;
    receivedPackets = 0;
    final user = _socketOwner.firstMatch(line);
    if (user != null) {
      name = user.group(1) ?? '';
      pid = int.tryParse(user.group(2)!);
    }
  }
  flush();

  return [
    for (final entry in totals.values)
      ProcessTraffic(
        pid: entry.pid ?? 0,
        name: entry.pid == null ? '未归属连接' : entry.name,
        sentBytes: entry.sentBytes,
        receivedBytes: entry.receivedBytes,
        sentPackets: entry.sentPackets,
        receivedPackets: entry.receivedPackets,
      ),
  ];
}

/// 解析一次完整采样输出，并把进程名和账号补全到连接数据上。
NetworkReading parseNetworkReading(String raw) {
  final sections = <String, StringBuffer>{};
  String? current;
  for (final line in raw.split('\n')) {
    final marker = _sectionMarker.firstMatch(line);
    if (marker != null) {
      current = marker.group(1);
      final buffer = sections.putIfAbsent(current!, StringBuffer.new);
      // 探针把退出码写在标记同一行（@@SSRC@@0），这段尾部要并入该段内容，
      // 否则退出码永远解析不到，会被当成「服务端没有 ss」。
      final tail = line.substring(marker.end).trim();
      if (tail.isNotEmpty) buffer.writeln(tail);
      continue;
    }
    if (current != null) sections[current]!.writeln(line);
  }

  final sockets = parseSocketTraffic(sections['SS']?.toString() ?? '');
  final table = parseProcessTable(sections['PS']?.toString() ?? '');
  final processes = [
    for (final socket in sockets)
      ProcessTraffic(
        pid: socket.pid,
        name: (table[socket.pid]?.name.isNotEmpty ?? false)
            ? table[socket.pid]!.name
            : socket.name,
        user: table[socket.pid]?.user ?? '',
        sentBytes: socket.sentBytes,
        receivedBytes: socket.receivedBytes,
        sentPackets: socket.sentPackets,
        receivedPackets: socket.receivedPackets,
        startedSeconds: table[socket.pid]?.startedSeconds ?? -1,
      ),
  ];

  final environment = sections['ENV']?.toString() ?? '';
  final ssOutput = sections['SS']?.toString().trim() ?? '';
  final psOutput = sections['PS']?.toString().trim() ?? '';
  final notes = <String>[];

  final truncated = !raw.contains('@@END@@');
  if (truncated) {
    notes.add('采样输出被截断，进程名和账号可能不完整。');
  }

  var socketToolAvailable = true;
  if (!sections.containsKey('SS')) {
    socketToolAvailable = false;
    notes.add('服务端没有返回 ss 输出，无法按进程统计。');
  } else if (_notFound.hasMatch(ssOutput)) {
    socketToolAvailable = false;
    notes.add('服务端未安装 ss 命令（iproute2），无法按进程统计。');
  } else if (_exitCode(sections['SSRC']) case final code? when code != 0) {
    socketToolAvailable = false;
    notes.add('执行 ss 失败（退出码 $code）：${_firstLine(ssOutput)}');
  } else if (_toolFailure.hasMatch(ssOutput)) {
    socketToolAvailable = false;
    notes.add('执行 ss 失败：${_firstLine(ssOutput)}');
  } else if (!sections.containsKey('SSRC')) {
    socketToolAvailable = false;
    notes.add('请在服务端安装 iproute2（提供 ss 命令）后刷新。');
  }

  var processToolAvailable = true;
  if (_notFound.hasMatch(psOutput)) {
    processToolAvailable = false;
    notes.add('服务端未安装 ps 命令（procps），进程名和系统账号不可用。');
  } else if (_exitCode(sections['PSRC']) case final code? when code != 0) {
    processToolAvailable = false;
    notes.add('执行 ps 失败（退出码 $code）：${_firstLine(psOutput)}');
  } else if (_toolFailure.hasMatch(psOutput)) {
    processToolAvailable = false;
    notes.add('执行 ps 失败：${_firstLine(psOutput)}');
  }

  // PID 1 不是本服务自身，说明已放开宿主 PID 命名空间（--pid=host）；
  // 老服务端不返回该段时按 false 处理，保持原有提示。
  final hostNamespaces =
      (sections['HOSTNS']?.toString().trim() ?? '') == 'host';

  return NetworkReading(
    interfaces: parseInterfaceCounters(sections['DEV']?.toString() ?? ''),
    processes: processes,
    container:
        environment.contains('dockerenv') ||
        environment.contains('containerenv'),
    hostNamespaces: hostNamespaces,
    operator: _user(sections['USER'], environment),
    note: notes.join(' '),
    socketToolAvailable: socketToolAvailable,
    processToolAvailable: processToolAvailable,
    truncated: truncated,
  );
}

/// 把逐次采样换算成“开始采样以来的累计值 + 实时速率”。
///
/// `ss` 只能看到活动连接，连接关闭后累计值会消失；这里对同一进程做单调累加，
/// 让概览页的数字只增不减，同时用相邻两次采样之差得到实时速率。进程名变化或
/// 运行秒数变小（PID 被复用）时按新进程重新累计。
class ProcessTrafficTracker {
  /// 连续多少轮缺席后丢弃记录，避免长期打开页面时无限增长。
  static const _missLimit = 30;

  final _tracks = <int, _Track>{};

  List<ProcessTraffic> update(List<ProcessTraffic> latest, double seconds) {
    final rows = <ProcessTraffic>[];
    final seen = <int>{};
    for (final sample in latest) {
      seen.add(sample.pid);
      var track = _tracks[sample.pid];
      // etimes 只会随进程变老而增大；变小说明 PID 被新进程复用。
      final restarted =
          track != null &&
          sample.startedSeconds >= 0 &&
          track.startedSeconds >= 0 &&
          sample.startedSeconds + 1 < track.startedSeconds;
      if (track == null ||
          restarted ||
          (track.name != sample.name && sample.name.isNotEmpty)) {
        track = _Track(sample.name, sample.user, sample.startedSeconds);
        _tracks[sample.pid] = track;
      }
      track.misses = 0;
      if (sample.startedSeconds >= 0) {
        track.startedSeconds = sample.startedSeconds;
      }
      if (sample.user.isNotEmpty) track.user = sample.user;
      final deltaSent = sample.sentBytes - track.liveSent;
      final deltaReceived = sample.receivedBytes - track.liveReceived;
      final deltaSentPackets = sample.sentPackets - track.liveSentPackets;
      final deltaReceivedPackets =
          sample.receivedPackets - track.liveReceivedPackets;
      track
        ..liveSent = sample.sentBytes
        ..liveReceived = sample.receivedBytes
        ..liveSentPackets = sample.sentPackets
        ..liveReceivedPackets = sample.receivedPackets;
      if (deltaSent > 0) track.sentBytes += deltaSent;
      if (deltaReceived > 0) track.receivedBytes += deltaReceived;
      if (deltaSentPackets > 0) track.sentPackets += deltaSentPackets;
      if (deltaReceivedPackets > 0) {
        track.receivedPackets += deltaReceivedPackets;
      }
      track
        ..sendRate = seconds > 0 && deltaSent > 0 ? deltaSent / seconds : 0
        ..receiveRate = seconds > 0 && deltaReceived > 0
            ? deltaReceived / seconds
            : 0;
      rows.add(
        ProcessTraffic(
          pid: sample.pid,
          name: track.name,
          user: track.user,
          sentBytes: track.sentBytes,
          receivedBytes: track.receivedBytes,
          sentPackets: track.sentPackets,
          receivedPackets: track.receivedPackets,
          sendRate: track.sendRate,
          receiveRate: track.receiveRate,
          startedSeconds: track.startedSeconds,
        ),
      );
    }
    _tracks.removeWhere((pid, track) {
      if (seen.contains(pid)) return false;
      track.misses++;
      return track.misses > _missLimit;
    });
    return rows;
  }
}

class _Track {
  _Track(this.name, this.user, this.startedSeconds);

  final String name;
  String user;
  int startedSeconds;
  int misses = 0;
  int liveSent = 0;
  int liveReceived = 0;
  int liveSentPackets = 0;
  int liveReceivedPackets = 0;
  int sentBytes = 0;
  int receivedBytes = 0;
  int sentPackets = 0;
  int receivedPackets = 0;
  double sendRate = 0;
  double receiveRate = 0;
}

class _SocketTotal {
  _SocketTotal(this.pid, this.name);

  final int? pid;
  String name;
  int sentBytes = 0;
  int receivedBytes = 0;
  int sentPackets = 0;
  int receivedPackets = 0;
}

final _whitespace = RegExp(r'\s+');
final _sectionMarker = RegExp(r'^@@(\w+)@@');
final _socketOwner = RegExp(r'\("([^"]*)",pid=(\d+)');
final _processRowWithTime = RegExp(r'^\s*(\d+)\s+(\S+)\s+(.+?)\s+(\d+)\s*$');
final _processRow = RegExp(r'^\s*(\d+)\s+(\S+)\s+(.*\S)?\s*$');
final _notFound = RegExp(r'not found|No such file|无法找到');
final _toolFailure = RegExp(
  r'Cannot open netlink|Operation not permitted|Permission denied|'
  r'Protocol not supported|Address family not supported|无法打开',
);

int? _exitCode(StringBuffer? section) =>
    int.tryParse(section?.toString().trim() ?? '');

String _firstLine(String value) {
  for (final line in value.split('\n')) {
    if (line.trim().isNotEmpty) return line.trim();
  }
  return '未知错误';
}

String _user(StringBuffer? section, String environment) {
  final value = section?.toString().trim() ?? '';
  if (value.isNotEmpty) return value;
  final lines = environment
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  return lines.isEmpty ? '' : lines.last;
}

/// 人类可读的字节数，例如 `139.9 MB`。
String formatBytes(num? bytes) {
  if (bytes == null) return '—';
  final value = bytes.toDouble();
  if (value < 1024) return '${value.round()} B';
  const units = ['KB', 'MB', 'GB', 'TB', 'PB'];
  var size = value / 1024;
  var index = 0;
  while (size >= 1024 && index < units.length - 1) {
    size /= 1024;
    index++;
  }
  return '${size.toStringAsFixed(size >= 100 ? 0 : 1)} ${units[index]}';
}

/// 人类可读的速率，例如 `354.1 KB/s`。
String formatRate(double? bytesPerSecond) {
  if (bytesPerSecond == null || bytesPerSecond <= 0) return '0 B/s';
  return '${formatBytes(bytesPerSecond)}/s';
}

/// 千分位整数，例如 `136,254,997`。
String formatCount(num? value) {
  if (value == null) return '—';
  final rounded = value.round();
  final digits = rounded.abs().toString();
  final buffer = StringBuffer(rounded < 0 ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) buffer.write(',');
    buffer.write(digits[i]);
  }
  return buffer.toString();
}
