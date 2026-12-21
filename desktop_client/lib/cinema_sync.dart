part of 'main.dart';

// 星巡影院 · Mac 播放进度同步
//
// 协议见 docs/cinema-sync.md。所有请求都走现有的加密 ServerApi.call：
//   {'op': 'cinema', 'request': {'action': '...', ...}}
//
// 观影档案令牌按服务器 origin 存进系统钥匙串（不保存 PIN）；播放会话只把
// sessionId 交给原生播放器，令牌始终只留在 Dart 内存里。

typedef CinemaCall = Future<dynamic> Function(Map<String, Object?> operation);

const _cinemaChannelName = 'xingxun/cinema';
const cinemaDeviceIdKey = 'cinema.device.id';
const cinemaSyncTimeout = Duration(seconds: 5);
final _cinemaDeviceIdPattern = RegExp(r'^[0-9a-f]{32}$');
final _cinemaPinPattern = RegExp(r'^\d{4,8}$');
final _cinemaPathSlashes = RegExp(r'^/+|/+$');

String _cinemaText(dynamic value) => value is String ? value : '';

double _cinemaNumber(dynamic value) => value is num ? value.toDouble() : 0;

int _cinemaCount(dynamic value) => value is num ? value.toInt() : 0;

String cinemaErrorText(Object error) {
  final text = error.toString();
  const prefix = 'Bad state: ';
  return text.startsWith(prefix) ? text.substring(prefix.length) : text;
}

/// 旧版服务端不认识 cinema 操作，会返回“请求格式无效”。
bool cinemaUnsupportedError(Object error) {
  final text = cinemaErrorText(error).toLowerCase();
  return text.contains('请求格式无效') ||
      text.contains('unknown op') ||
      text.contains('unknown action') ||
      text.contains('unsupported');
}

bool cinemaAuthError(Object error) {
  final text = cinemaErrorText(error).toLowerCase();
  return text.contains('令牌') ||
      text.contains('token') ||
      text.contains('档案不存在') ||
      text.contains('档案已删除') ||
      text.contains('unauthorized');
}

/// 32 位十六进制随机 ID（会话 ID 与设备 ID 共用）。
String cinemaRandomId() {
  final random = Random.secure();
  return List<int>.generate(
    16,
    (_) => random.nextInt(256),
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

String cinemaCanonicalOrigin(String address) {
  final trimmed = address.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) {
    return trimmed.replaceAll(_cinemaPathSlashes, '').toLowerCase();
  }
  final scheme = uri.scheme.toLowerCase();
  final host = uri.host.toLowerCase();
  var path = uri.path;
  while (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path == '/') path = '';
  // Dart 的 Uri 会把显式写出的默认端口（如 https://host:443）规范化掉，而
  // Apple TV 的 URLComponents 会保留它。这里按原始地址保留端口，保证
  // 两边对同一个连接地址算出相同的 originHash。
  final port = _cinemaExplicitPort(trimmed) ?? (uri.hasPort ? uri.port : null);
  final authority = StringBuffer();
  if (uri.userInfo.isNotEmpty) authority.write('${uri.userInfo}@');
  authority.write(host.contains(':') ? '[$host]' : host);
  if (port != null) authority.write(':$port');
  return '$scheme://$authority${Uri(path: path)}';
}

int? _cinemaExplicitPort(String address) {
  final match = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*://([^/?#]*)')
      .firstMatch(address);
  if (match == null) return null;
  var authority = match.group(1)!;
  final at = authority.lastIndexOf('@');
  if (at >= 0) authority = authority.substring(at + 1);
  final port = RegExp(r':(\d+)$').firstMatch(authority);
  return port == null ? null : int.tryParse(port.group(1)!);
}

String cinemaOriginHash(String origin) => sha256
    .convert(utf8.encode(cinemaCanonicalOrigin(origin)))
    .toString()
    .substring(0, 16);

String cinemaPathHash(String relativePath) =>
    sha256.convert(utf8.encode(relativePath)).toString().substring(0, 16);

/// 与 Apple TV `TVMovie.syncKey` 的 path 回退分支一致：
/// `path:<canonicalOrigin 的 sha256 前 16 位>:<relativePath 的 sha256 前 16 位>`。
String cinemaContentKey(String origin, String relativePath) =>
    'path:${cinemaOriginHash(origin)}:${cinemaPathHash(relativePath)}';

/// Apple TV `record` 使用的完成阈值：时间达到
/// `min(duration * 0.98, max(duration / 2, duration - 3))` 即视为看完
/// （剩余不足 2% 或最后 3 秒；很短的片段取一半）。
bool cinemaCompleted(double time, double duration) {
  if (!time.isFinite || !duration.isFinite || duration <= 0) return false;
  final threshold = min(duration * 0.98, max(duration / 2, duration - 3));
  return time >= threshold;
}

String cinemaTitleForPath(String relativePath) {
  final name = relativePath.split('/').last;
  final dot = name.lastIndexOf('.');
  final title = dot > 0 ? name.substring(0, dot) : name;
  return title.isEmpty ? name : title;
}

class CinemaProfile {
  const CinemaProfile({
    required this.id,
    required this.name,
    required this.color,
    required this.hasPin,
  });

  factory CinemaProfile.fromJson(Map<String, dynamic> json) => CinemaProfile(
    id: _cinemaText(json['id']),
    name: _cinemaText(json['name']),
    color: _cinemaText(json['color']),
    hasPin: json['has_pin'] == true,
  );

  final String id, name, color;
  final bool hasPin;

  String get displayName => name.trim().isEmpty ? '未命名档案' : name;

  Color get swatch {
    final raw = color.replaceFirst('#', '');
    final value = raw.length == 6 ? int.tryParse(raw, radix: 16) : null;
    return value == null ? const Color(0xfff2b24c) : Color(0xff000000 | value);
  }

  String get initial {
    final trimmed = name.trim();
    return trimmed.isEmpty ? '?' : String.fromCharCode(trimmed.runes.first);
  }
}

/// 本机钥匙串保存的观影档案凭据。PIN 不在其中。
class CinemaCredential {
  const CinemaCredential({
    required this.profileId,
    required this.profileName,
    required this.token,
  });

  factory CinemaCredential.fromJson(Map<String, dynamic> json) =>
      CinemaCredential(
        profileId: _cinemaText(json['profileId']),
        profileName: _cinemaText(json['profileName']),
        token: _cinemaText(json['token']),
      );

  final String profileId, profileName, token;

  String get displayName => profileName.trim().isEmpty ? '未命名档案' : profileName;

  Map<String, Object?> toJson() => {
    'profileId': profileId,
    'profileName': profileName,
    'token': token,
  };
}

/// `unlock_profile` / `create_profile` 的结果：档案与一次性签发的设备令牌。
class CinemaAuth {
  const CinemaAuth({required this.profile, required this.token});

  final CinemaProfile profile;
  final String token;

  CinemaCredential get credential => CinemaCredential(
    profileId: profile.id,
    profileName: profile.name,
    token: token,
  );
}

class CinemaDevice {
  const CinemaDevice({
    required this.id,
    required this.name,
    required this.kind,
  });

  final String id, name, kind;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'kind': kind};
}

class CinemaProgress {
  const CinemaProgress({
    required this.key,
    required this.title,
    required this.path,
    required this.time,
    required this.duration,
    required this.completed,
    required this.removed,
    required this.updatedAt,
  });

  factory CinemaProgress.fromJson(Map<String, dynamic> json) => CinemaProgress(
    key: _cinemaText(json['key']),
    title: _cinemaText(json['title']),
    path: _cinemaText(json['path']),
    time: _cinemaNumber(json['time']),
    duration: _cinemaNumber(json['duration']),
    completed: json['completed'] == true,
    removed: json['removed'] == true,
    updatedAt: _cinemaCount(json['updated_at']),
  );

  final String key, title, path;
  final double time, duration;
  final bool completed, removed;
  final int updatedAt;
}

class CinemaPlaybackStart {
  const CinemaPlaybackStart._({
    this.sessionId,
    this.startSeconds = 0,
    this.title = '',
  });

  /// 没有凭据、旧服务端或同步失败：保持原来的本地播放行为。
  const CinemaPlaybackStart.none() : this._();

  final String? sessionId;
  final double startSeconds;
  final String title;

  bool get active => sessionId != null;
}

Map<String, Object?> cinemaOperation(
  String action, [
  Map<String, Object?> request = const {},
]) => {
  'op': 'cinema',
  'request': <String, Object?>{'action': action, ...request},
};

/// 构造一条 [ProgressUpdate]。字段与协议一致（snake_case，可选字段缺省即不传）。
Map<String, Object?> cinemaProgressEntry({
  required String key,
  required double time,
  required double duration,
  bool completed = false,
  bool remove = false,
  String? title,
  String? path,
}) {
  final safeDuration = duration.isFinite && duration > 0 ? duration : 0.0;
  final safeTime = time.isFinite
      ? time.clamp(0.0, safeDuration).toDouble()
      : 0.0;
  return {
    'key': key,
    'time': safeTime,
    'duration': safeDuration,
    'completed': completed,
    'remove': remove,
    if (title != null && title.isNotEmpty) 'title': title,
    if (path != null && path.isNotEmpty) 'path': path,
  };
}

/// 影院 API 的薄封装。测试时可以直接注入 [CinemaCall] 替身。
class CinemaApi {
  const CinemaApi(this.call);

  factory CinemaApi.of(ServerApi api) => CinemaApi(api.call);

  final CinemaCall call;

  Future<dynamic> _call(
    String action, [
    Map<String, Object?> request = const {},
  ]) => call(cinemaOperation(action, request));

  Future<List<CinemaProfile>> listProfiles() async {
    final result = await _call('list_profiles');
    final raw = result is Map ? result['profiles'] : null;
    final profiles = <CinemaProfile>[];
    if (raw is List) {
      for (final entry in raw) {
        if (entry is! Map) continue;
        final profile = CinemaProfile.fromJson(
          Map<String, dynamic>.from(entry),
        );
        if (profile.id.isNotEmpty) profiles.add(profile);
      }
    }
    return profiles;
  }

  Future<CinemaAuth> _authenticate(
    String action,
    Map<String, Object?> request,
  ) async {
    final result = await _call(action, request);
    final rawProfile = result is Map ? result['profile'] : null;
    final token = result is Map ? _cinemaText(result['token']) : '';
    if (token.isEmpty || rawProfile is! Map) {
      throw const FormatException('服务器返回了不完整的档案信息');
    }
    final profile = CinemaProfile.fromJson(
      Map<String, dynamic>.from(rawProfile),
    );
    if (profile.id.isEmpty) {
      throw const FormatException('服务器返回了不完整的档案信息');
    }
    return CinemaAuth(profile: profile, token: token);
  }

  Future<CinemaAuth> unlockProfile(String id, {String? pin}) => _authenticate(
    'unlock_profile',
    {'id': id, if (pin != null && pin.isNotEmpty) 'pin': pin},
  );

  Future<CinemaAuth> createProfile(String name, {String? pin}) => _authenticate(
    'create_profile',
    {'name': name, if (pin != null && pin.isNotEmpty) 'pin': pin},
  );

  Future<Map<String, dynamic>> sync({
    required String token,
    required CinemaDevice device,
    int? since,
  }) async {
    final result = await _call('sync', {
      'token': token,
      'device': device.toJson(),
      'since': ?since,
    });
    return result is Map
        ? Map<String, dynamic>.from(result)
        : <String, dynamic>{};
  }

  Future<Map<String, dynamic>> updateProgress({
    required String token,
    required String deviceId,
    required List<Map<String, Object?>> entries,
  }) async {
    final result = await _call('update_progress', {
      'token': token,
      'device_id': deviceId,
      'entries': entries,
    });
    return result is Map
        ? Map<String, dynamic>.from(result)
        : <String, dynamic>{};
  }
}

/// 观影档案令牌按服务器 origin 隔离保存。只存 `{profileId, profileName, token}`。
class CinemaStore {
  const CinemaStore([
    this.storage = const FlutterSecureStorage(
      mOptions: MacOsOptions(usesDataProtectionKeychain: false),
    ),
  ]);

  final FlutterSecureStorage storage;

  static const _prefix = 'xingxun.cinema.v1.';

  /// 钥匙串条目的键由规范化 origin 的 SHA-256 得出，不直接暴露服务器地址。
  static String credentialKey(String origin) =>
      '$_prefix${sha256.convert(utf8.encode(cinemaCanonicalOrigin(origin)))}';

  Future<CinemaCredential?> loadCredential(String origin) async {
    final raw = await storage.read(key: credentialKey(origin));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final credential = CinemaCredential.fromJson(decoded);
        if (credential.profileId.isNotEmpty && credential.token.isNotEmpty) {
          return credential;
        }
      }
    } on FormatException {
      // 损坏的本地元数据当作未登录处理，不阻塞重新解锁。
    }
    return null;
  }

  Future<void> saveCredential(String origin, CinemaCredential credential) =>
      storage.write(
        key: credentialKey(origin),
        value: jsonEncode(credential.toJson()),
      );

  Future<void> clearCredential(String origin) =>
      storage.delete(key: credentialKey(origin));
}

/// 稳定的本机设备 ID：首次生成 32 位十六进制并保存在 SharedPreferences。
Future<String> loadCinemaDeviceId() async {
  final preferences = await SharedPreferences.getInstance();
  final existing = preferences.getString(cinemaDeviceIdKey);
  if (existing != null && _cinemaDeviceIdPattern.hasMatch(existing)) {
    return existing;
  }
  final id = cinemaRandomId();
  await preferences.setString(cinemaDeviceIdKey, id);
  return id;
}

String cinemaDeviceName() {
  try {
    final name = Platform.localHostname.trim();
    if (name.isNotEmpty) return name;
  } catch (_) {
    // Platform.localHostname 在某些平台不可用，退回固定名字。
  }
  return 'Mac';
}

Future<CinemaDevice> cinemaLocalDevice() async => CinemaDevice(
  id: await loadCinemaDeviceId(),
  name: cinemaDeviceName(),
  kind: 'mac',
);

/// 正在播放的影院会话：令牌只在内存里，原生播放器只知道 sessionId。
/// 同一会话的 update_progress 请求按顺序串行发送，避免迟到的请求覆盖新位置。
class CinemaPlayback {
  CinemaPlayback._({
    required this.sessionId,
    required this.api,
    required this.call,
    required this.token,
    required this.key,
    required this.path,
    required this.title,
    required this.deviceId,
  });

  static final Map<String, CinemaPlayback> _sessions = {};

  final String sessionId;
  final ServerApi api;
  final CinemaCall call;
  final String token, key, path, title, deviceId;

  Future<void> _chain = Future<void>.value();
  bool _completedSent = false;
  bool _closed = false;

  bool get closed => _closed;

  /// 开始播放前读取同步进度。任何失败（无凭据、旧服务端、网络错误）都返回
  /// [CinemaPlaybackStart.none]，调用方按原来的方式播放。
  static Future<CinemaPlaybackStart> start(
    ServerApi api,
    String relativePath, {
    CinemaStore store = const CinemaStore(),
  }) async {
    if (relativePath.trim().isEmpty) return const CinemaPlaybackStart.none();
    final origin = api.profile.origin;
    CinemaCredential? credential;
    try {
      credential = await store.loadCredential(origin);
    } catch (_) {
      credential = null;
    }
    if (credential == null) return const CinemaPlaybackStart.none();

    final key = cinemaContentKey(origin, relativePath);
    final title = cinemaTitleForPath(relativePath);
    try {
      final device = await cinemaLocalDevice();
      final reply = await CinemaApi.of(api)
          .sync(token: credential.token, device: device)
          .timeout(cinemaSyncTimeout);
      var startSeconds = 0.0;
      final rows = reply['progress'];
      if (rows is List) {
        for (final raw in rows) {
          if (raw is! Map) continue;
          final row = CinemaProgress.fromJson(Map<String, dynamic>.from(raw));
          if (row.key != key) continue;
          // 已删除或已看完的行不续播；后面的行覆盖前面的行（增量同步语义）。
          if (row.removed || row.completed) {
            startSeconds = 0;
            continue;
          }
          if (!row.duration.isFinite || row.duration <= 0) continue;
          final time = row.time.clamp(0.0, row.duration).toDouble();
          // 已到完成点的旧进度不续播，从头开始。
          startSeconds = cinemaCompleted(time, row.duration) ? 0 : time;
        }
      }
      final sessionId = cinemaRandomId();
      _sessions[sessionId] = CinemaPlayback._(
        sessionId: sessionId,
        api: api,
        call: api.call,
        token: credential.token,
        key: key,
        path: relativePath,
        title: title,
        deviceId: device.id,
      );
      return CinemaPlaybackStart._(
        sessionId: sessionId,
        startSeconds: startSeconds,
        title: title,
      );
    } catch (_) {
      // 旧服务端、网络错误与令牌失效都不能阻塞本机播放。
      return const CinemaPlaybackStart.none();
    }
  }

  static Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != 'playback') return;
    final args = call.arguments;
    if (args is Map) handleNativeProgress(Map<String, dynamic>.from(args));
  }

  /// 原生播放器通过 xingxun/cinema 的 playback 方法上报：
  /// `{sessionId, time, duration, completed, playing, closed?}`。
  static void handleNativeProgress(Map<String, dynamic> args) {
    final session = _sessions[_cinemaText(args['sessionId'])];
    if (session == null) return;
    session._report(
      time: _cinemaNumber(args['time']),
      duration: _cinemaNumber(args['duration']),
      completed: args['completed'] == true,
      closed: args['closed'] == true,
    );
  }

  void _report({
    required double time,
    required double duration,
    required bool completed,
    required bool closed,
  }) {
    if (_closed) return;
    if (!duration.isFinite || duration <= 0) {
      if (closed) _close();
      return;
    }
    final safeTime = time.isFinite ? time.clamp(0.0, duration).toDouble() : 0.0;
    final done = completed || cinemaCompleted(safeTime, duration);
    if (done) {
      // 看完只上报一次；之后若用户拖回前面继续看，非完成的上报会重新开启进度。
      if (_completedSent) {
        if (closed) _close();
        return;
      }
      _completedSent = true;
    } else {
      _completedSent = false;
    }
    final entry = cinemaProgressEntry(
      key: key,
      time: safeTime,
      duration: duration,
      completed: done,
      remove: !done && safeTime < 3,
      title: title,
      path: path,
    );
    final operation = cinemaOperation('update_progress', {
      'token': token,
      'device_id': deviceId,
      'entries': [entry],
    });
    final send = call;
    _chain = _chain.then((_) async {
      try {
        await send(operation);
      } catch (_) {
        // 令牌失效、旧服务端或网络中断只影响这一次上报，不能打断本机播放。
      }
    });
    if (closed) _close();
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    final id = sessionId;
    unawaited(
      _chain.whenComplete(() {
        if (identical(_sessions[id], this)) _sessions.remove(id);
      }),
    );
  }

  /// 播放窗口关闭（原生 play 调用返回）后调用：等已排队的上报发完再移除会话。
  static Future<void> finish(String? sessionId) async {
    if (sessionId == null) return;
    final session = _sessions[sessionId];
    if (session == null) return;
    session._closed = true;
    await session._chain;
    if (identical(_sessions[sessionId], session)) _sessions.remove(sessionId);
  }

  /// 仅测试使用：清空会话表。
  @visibleForTesting
  static void debugReset() {
    for (final session in _sessions.values) {
      session._closed = true;
    }
    _sessions.clear();
  }
}

const cinemaMethodChannel = MethodChannel(_cinemaChannelName);
bool _cinemaChannelInstalled = false;

/// 注册原生播放器的进度回调（xingxun/cinema → playback）。整个进程只注册一次。
void installCinemaSyncChannel() {
  if (_cinemaChannelInstalled) return;
  _cinemaChannelInstalled = true;
  cinemaMethodChannel.setMethodCallHandler(CinemaPlayback._onNativeCall);
}

bool cinemaValidPin(String pin) => _cinemaPinPattern.hasMatch(pin);
