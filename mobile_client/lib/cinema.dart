part of 'main.dart';

// 星巡影院 · iPhone 遥控与同步
//
// 所有请求都走现有的加密 ServerApi.call：
//   {'op': 'cinema', 'request': {'action': '<profile|sync|remote action>', ...}}
// 协议见 docs/cinema-sync.md。令牌与设备 ID 存在系统钥匙串（不保存 PIN）。

String _cinemaText(dynamic value) => value is String ? value : '';

double _cinemaNumber(dynamic value) => value is num ? value.toDouble() : 0;

int _cinemaCount(dynamic value) => value is num ? value.toInt() : 0;

String _cinemaErrorText(Object error) {
  final text = error.toString();
  const prefix = 'Bad state: ';
  return text.startsWith(prefix) ? text.substring(prefix.length) : text;
}

bool _cinemaUnsupportedError(Object error) {
  final text = _cinemaErrorText(error).toLowerCase();
  return text.contains('请求格式无效') ||
      text.contains('unknown op') ||
      text.contains('unknown action') ||
      text.contains('unsupported');
}

bool _cinemaAuthError(Object error) {
  final text = _cinemaErrorText(error).toLowerCase();
  return text.contains('令牌') ||
      text.contains('token') ||
      text.contains('档案不存在') ||
      text.contains('档案已删除') ||
      text.contains('unauthorized');
}

String _cinemaClock(double seconds) {
  final total = (!seconds.isFinite || seconds < 0) ? 0 : seconds.round();
  String two(int value) => value.toString().padLeft(2, '0');
  final hours = total ~/ 3600;
  final minutes = (total % 3600) ~/ 60;
  final secs = total % 60;
  return hours > 0
      ? '$hours:${two(minutes)}:${two(secs)}'
      : '${two(minutes)}:${two(secs)}';
}

String _cinemaRandomId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}

class CinemaProfile {
  const CinemaProfile({
    required this.id,
    required this.name,
    required this.color,
    required this.hasPin,
  });

  factory CinemaProfile.fromJson(Json json) => CinemaProfile(
    id: _cinemaText(json['id']),
    name: _cinemaText(json['name']),
    color: _cinemaText(json['color']),
    hasPin: json['has_pin'] == true,
  );

  final String id, name, color;
  final bool hasPin;

  String get displayName => name.isEmpty ? '未命名档案' : name;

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

class CinemaSession {
  const CinemaSession({
    required this.profileId,
    required this.profileName,
    required this.token,
  });

  final String profileId, profileName, token;
}

/// Apple TV 上报的当前播放快照（heartbeat 的 state）。
class CinemaPlayback {
  const CinemaPlayback({
    required this.title,
    required this.time,
    required this.duration,
    required this.playing,
  });

  factory CinemaPlayback.fromJson(Json json) => CinemaPlayback(
    title: _cinemaText(json['title']),
    time: _cinemaNumber(json['time']),
    duration: _cinemaNumber(json['duration']),
    playing: json['playing'] == true,
  );

  final String title;
  final double time, duration;
  final bool playing;

  String get displayTitle => title.isEmpty ? '未命名影片' : title;

  double get safeTime =>
      duration > 0 ? time.clamp(0.0, duration).toDouble() : 0;

  double get fraction =>
      duration > 0 ? (time / duration).clamp(0.0, 1.0).toDouble() : 0;
}

class CinemaDevice {
  const CinemaDevice({
    required this.id,
    required this.name,
    required this.kind,
    required this.online,
    required this.lastSeen,
    this.state,
  });

  factory CinemaDevice.fromJson(Json json) {
    final raw = json['state'];
    return CinemaDevice(
      id: _cinemaText(json['id']),
      name: _cinemaText(json['name']),
      kind: _cinemaText(json['kind']),
      online: json['online'] == true,
      lastSeen: _cinemaCount(json['last_seen']),
      state: raw is Map<String, dynamic> ? CinemaPlayback.fromJson(raw) : null,
    );
  }

  final String id, name, kind;
  final bool online;
  final int lastSeen;
  final CinemaPlayback? state;

  /// 只有 Apple TV 接收并轮询遥控指令；Mac 客户端目前只同步播放进度，
  /// 不会消费指令，因此不出现在手机遥控列表里。
  bool get isTarget => kind == 'tv';

  String get displayName =>
      name.isEmpty ? (kind == 'tv' ? 'Apple TV' : 'Mac') : name;

  String get kindLabel => kind == 'tv' ? 'Apple TV' : 'Mac';
}

class CinemaProgress {
  const CinemaProgress({
    required this.key,
    required this.title,
    required this.serverId,
    required this.path,
    required this.time,
    required this.duration,
    required this.updatedAt,
    required this.removed,
  });

  factory CinemaProgress.fromJson(Json json) => CinemaProgress(
    key: _cinemaText(json['key']),
    title: _cinemaText(json['title']),
    serverId: _cinemaText(json['server_id']),
    path: _cinemaText(json['path']),
    time: _cinemaNumber(json['time']),
    duration: _cinemaNumber(json['duration']),
    updatedAt: _cinemaCount(json['updated_at']),
    removed: json['removed'] == true,
  );

  final String key, title, serverId, path;
  final double time, duration;
  final int updatedAt;
  final bool removed;

  String get displayTitle => title.isEmpty ? key : title;

  double get fraction =>
      duration > 0 ? (time / duration).clamp(0.0, 1.0).toDouble() : 0;
}

class CinemaListItem {
  const CinemaListItem({
    required this.key,
    required this.kind,
    required this.title,
    required this.serverId,
    required this.path,
    required this.year,
    required this.season,
    required this.episode,
    required this.updatedAt,
    required this.removed,
  });

  factory CinemaListItem.fromJson(Json json) {
    final item = json['item'];
    final itemMap = item is Map<String, dynamic> ? item : <String, dynamic>{};
    return CinemaListItem(
      key: _cinemaText(json['key']),
      kind: _cinemaText(json['kind']),
      title: _cinemaText(itemMap['title']),
      serverId: _cinemaText(itemMap['server_id']),
      path: _cinemaText(itemMap['path']),
      year: _cinemaCount(itemMap['year']),
      season: _cinemaCount(itemMap['season']),
      episode: _cinemaCount(itemMap['episode']),
      updatedAt: _cinemaCount(json['updated_at']),
      removed: json['removed'] == true,
    );
  }

  final String key, kind, title, serverId, path;
  final int year, season, episode, updatedAt;
  final bool removed;

  String get displayTitle => title.isEmpty ? key : title;

  String get detail => [
    if (year > 0) '$year',
    if (season > 0) '第 $season 季',
    if (episode > 0) '第 $episode 集',
  ].join(' · ');
}

/// 把观影档案令牌与设备 ID 存进系统钥匙串，按服务器地址隔离。
/// PIN 只用于当次请求，永远不会写入这里。
class CinemaStore {
  const CinemaStore([
    this.storage = const FlutterSecureStorage(
      iOptions: IOSOptions(
        accountName: 'xingxun.cinema',
        accessibility: KeychainAccessibility.unlocked_this_device,
      ),
    ),
  ]);

  final FlutterSecureStorage storage;
  static const _prefix = 'xingxun.cinema.v1.';

  Future<String> _key(String address, String purpose) async {
    final digest = await Sha256().hash(utf8.encode('$purpose\n$address'));
    return '$_prefix${base64Url.encode(digest.bytes)}';
  }

  Future<CinemaSession?> loadSession(String address) async {
    final raw = await storage.read(key: await _key(address, 'session'));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final id = _cinemaText(decoded['profile_id']);
        final token = _cinemaText(decoded['token']);
        if (id.isNotEmpty && token.isNotEmpty) {
          return CinemaSession(
            profileId: id,
            profileName: _cinemaText(decoded['profile_name']),
            token: token,
          );
        }
      }
    } on FormatException {
      // 损坏的本地元数据当作未登录处理，不阻塞重新解锁。
    }
    return null;
  }

  Future<void> saveSession(String address, CinemaSession session) async =>
      storage.write(
        key: await _key(address, 'session'),
        value: jsonEncode({
          'profile_id': session.profileId,
          'profile_name': session.profileName,
          'token': session.token,
        }),
      );

  Future<void> clearSession(String address) async =>
      storage.delete(key: await _key(address, 'session'));

  /// 稳定设备 ID（32 位十六进制），首次生成后持久化；不使用任何硬件标识。
  Future<String> loadDeviceId(String address) async {
    final key = await _key(address, 'device');
    final raw = await storage.read(key: key);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          final id = _cinemaText(decoded['device_id']);
          if (id.isNotEmpty && id.length <= 64) return id;
        }
      } on FormatException {
        // 重新生成。
      }
    }
    final id = _cinemaRandomId();
    await storage.write(key: key, value: jsonEncode({'device_id': id}));
    return id;
  }
}

class _CinemaNotice extends StatelessWidget {
  const _CinemaNotice({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title, body;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 56, color: const Color(0xff8aa0bd)),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: navy,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            body,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 13,
              height: 1.5,
              color: Color(0xff526680),
            ),
          ),
        ],
      ),
    ),
  );
}

const _cinemaHintStyle = TextStyle(fontSize: 13, color: Color(0xff526680));

class CinemaRemote extends StatefulWidget {
  const CinemaRemote({
    super.key,
    required this.address,
    required this.active,
    this.api,
    this.store = const CinemaStore(),
    this.call,
    this.refreshInterval = const Duration(seconds: 2),
    this.deviceName = 'iPhone',
  });

  final ServerApi? api;
  final String address;
  final bool active;
  final CinemaStore store;

  /// 测试时可注入一个不经过网络的调用回调，形状与 [ServerApi.call] 相同。
  final Future<dynamic> Function(Map<String, Object?> operation)? call;

  final Duration refreshInterval;
  final String deviceName;

  @override
  State<CinemaRemote> createState() => _CinemaRemoteState();
}

class _CinemaRemoteState extends State<CinemaRemote>
    with WidgetsBindingObserver {
  final _name = TextEditingController();
  final _pin = TextEditingController();

  bool _initialized = false, _loading = false, _busy = false;
  bool _unsupported = false, _foreground = true;
  bool _creating = false, _commandBusy = false, _syncedOnce = false;
  bool _refreshing = false;

  String? _loadError, _authError, _statusError, _notice;
  List<CinemaProfile> _profiles = const [];
  String? _selectedProfileId;
  CinemaSession? _session;
  String? _deviceId;
  int? _revision;
  int _epoch = 0;

  Timer? _timer;

  final Map<String, CinemaProgress> _progress = {};
  final Map<String, CinemaListItem> _lists = {};
  List<CinemaDevice> _devices = const [];
  String? _targetId;

  // Seek 预览：拖动期间及发送后短暂保留，避免下一次心跳前滑块跳回原位。
  String? _seekDeviceId;
  double? _seekValue;
  DateTime? _seekAt;

  bool get _hasTransport => widget.call != null || widget.api != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.active) unawaited(_ensureInit());
  }

  @override
  void didUpdateWidget(covariant CinemaRemote oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.address != widget.address || oldWidget.api != widget.api) {
      _resetForNewServer();
      return;
    }
    if (widget.active && !oldWidget.active) {
      unawaited(_ensureInit());
      if (_session != null && !_unsupported) {
        _startTimer();
        if (_initialized) unawaited(_refreshNow());
      }
    } else if (!widget.active && oldWidget.active) {
      _stopTimer();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (foreground && widget.active) {
      _startTimer();
      if (_session != null && !_unsupported) unawaited(_refreshNow());
    } else {
      _stopTimer();
    }
  }

  @override
  void dispose() {
    _epoch++;
    _stopTimer();
    WidgetsBinding.instance.removeObserver(this);
    _name.dispose();
    _pin.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- 生命周期

  Future<void> _ensureInit() async {
    if (_initialized) return;
    _initialized = true;
    if (!_hasTransport) return;
    setState(() => _loading = true);
    CinemaSession? session;
    try {
      session = await widget.store.loadSession(widget.address);
    } catch (_) {
      // 钥匙串不可用时仍允许在本次运行中解锁，令牌仅保存在内存。
      session = null;
    }
    if (!mounted) return;
    if (session == null) {
      await _loadProfiles();
      return;
    }
    _epoch++;
    setState(() {
      _loading = false;
      _session = session;
      _revision = null;
      _syncedOnce = false;
      _progress.clear();
      _lists.clear();
    });
    _startTimer();
    if (widget.active) await _refreshNow();
  }

  void _resetForNewServer() {
    _stopTimer();
    _epoch++;
    _initialized = false;
    _loading = false;
    _busy = false;
    _unsupported = false;
    _creating = false;
    _commandBusy = false;
    _syncedOnce = false;
    _refreshing = false;
    _loadError = null;
    _authError = null;
    _statusError = null;
    _notice = null;
    _profiles = const [];
    _selectedProfileId = null;
    _session = null;
    _deviceId = null;
    _revision = null;
    _progress.clear();
    _lists.clear();
    _devices = const [];
    _targetId = null;
    _seekDeviceId = null;
    _seekValue = null;
    _seekAt = null;
    _pin.clear();
    _name.clear();
    if (widget.active) unawaited(_ensureInit());
  }

  bool get _canPoll =>
      mounted &&
      widget.active &&
      _foreground &&
      _session != null &&
      !_unsupported &&
      _hasTransport;

  void _startTimer() {
    _timer?.cancel();
    _timer = null;
    if (!_canPoll) return;
    _timer = Timer.periodic(
      widget.refreshInterval,
      (_) => unawaited(_refreshNow()),
    );
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  // ------------------------------------------------------------------ 协议

  Future<dynamic> _call(String action, Map<String, Object?> request) {
    final operation = <String, Object?>{
      'op': 'cinema',
      'request': <String, Object?>{'action': action, ...request},
    };
    final override = widget.call;
    if (override != null) return override(operation);
    final api = widget.api;
    if (api == null) return Future.error(StateError('未连接服务器'));
    return api.call(operation);
  }

  Future<String> _ensureDeviceId() async {
    final existing = _deviceId;
    if (existing != null) return existing;
    try {
      return _deviceId = await widget.store.loadDeviceId(widget.address);
    } catch (_) {
      // 钥匙串不可用时本次运行仍使用一个随机 ID，服务端只要求它在当前设备上稳定。
      return _deviceId = _cinemaRandomId();
    }
  }

  Future<void> _refreshNow() async {
    final session = _session;
    if (session == null || !_hasTransport || _refreshing) return;
    _refreshing = true;
    final epoch = _epoch;
    bool sameSession() =>
        mounted && epoch == _epoch && _session?.token == session.token;
    try {
      final deviceId = await _ensureDeviceId();
      if (!sameSession()) return;
      final device = <String, Object?>{
        'id': deviceId,
        'name': widget.deviceName,
        'kind': 'iphone',
      };
      await _call('heartbeat', {'token': session.token, 'device': device});
      if (!sameSession()) return;
      final devicesResult = await _call('devices', {'token': session.token});
      if (!sameSession()) return;
      final syncRequest = <String, Object?>{
        'token': session.token,
        'device': device,
      };
      if (_revision != null) syncRequest['since'] = _revision;
      final syncResult = await _call('sync', syncRequest);
      if (!sameSession()) return;
      setState(() {
        _applyDevices(devicesResult);
        _applySync(syncResult);
        _statusError = null;
      });
    } catch (error) {
      if (!sameSession()) return;
      if (_cinemaUnsupportedError(error)) {
        _markUnsupported();
      } else if (_cinemaAuthError(error)) {
        await _expireSession();
      } else {
        setState(() => _statusError = _cinemaErrorText(error));
      }
    } finally {
      _refreshing = false;
    }
  }

  void _applyDevices(dynamic result) {
    final raw = result is Map<String, dynamic> ? result['devices'] : null;
    final targets = <CinemaDevice>[];
    if (raw is List) {
      for (final entry in raw) {
        if (entry is! Map<String, dynamic>) continue;
        final device = CinemaDevice.fromJson(entry);
        if (device.id.isNotEmpty && device.isTarget) targets.add(device);
      }
    }
    targets.sort((a, b) {
      if (a.online != b.online) return a.online ? -1 : 1;
      final byName = a.displayName.compareTo(b.displayName);
      return byName != 0 ? byName : a.id.compareTo(b.id);
    });
    _devices = targets;
    if (_targetId == null || !targets.any((d) => d.id == _targetId)) {
      _targetId =
          targets.where((d) => d.online).firstOrNull?.id ??
          targets.firstOrNull?.id;
    }
    if (_seekDeviceId != null && !targets.any((d) => d.id == _seekDeviceId)) {
      _seekDeviceId = null;
      _seekValue = null;
      _seekAt = null;
    }
  }

  void _applySync(dynamic result) {
    if (result is! Map<String, dynamic>) return;
    if (result['reset'] == true) {
      _progress.clear();
      _lists.clear();
    }
    final progressRaw = result['progress'];
    if (progressRaw is List) {
      for (final entry in progressRaw) {
        if (entry is! Map<String, dynamic>) continue;
        final row = CinemaProgress.fromJson(entry);
        if (row.key.isEmpty) continue;
        if (row.removed) {
          _progress.remove(row.key);
        } else {
          _progress[row.key] = row;
        }
      }
    }
    final listsRaw = result['lists'];
    if (listsRaw is List) {
      for (final entry in listsRaw) {
        if (entry is! Map<String, dynamic>) continue;
        final row = CinemaListItem.fromJson(entry);
        if (row.key.isEmpty) continue;
        final mapKey = '${row.kind}\u0000${row.key}';
        if (row.removed) {
          _lists.remove(mapKey);
        } else {
          _lists[mapKey] = row;
        }
      }
    }
    final revision = result['revision'];
    if (revision is num) _revision = revision.toInt();
    _syncedOnce = true;
  }

  void _markUnsupported() {
    _stopTimer();
    _epoch++;
    _session = null;
    _revision = null;
    _progress.clear();
    _lists.clear();
    _devices = const [];
    _targetId = null;
    _statusError = null;
    _syncedOnce = false;
    _loading = false;
    _seekDeviceId = null;
    _seekValue = null;
    _seekAt = null;
    if (mounted) setState(() => _unsupported = true);
  }

  Future<void> _expireSession() async {
    _stopTimer();
    _epoch++;
    _session = null;
    _revision = null;
    _progress.clear();
    _lists.clear();
    _devices = const [];
    _targetId = null;
    _statusError = null;
    _syncedOnce = false;
    _seekDeviceId = null;
    _seekValue = null;
    _seekAt = null;
    _pin.clear();
    try {
      await widget.store.clearSession(widget.address);
    } catch (_) {
      // 即使钥匙串清除失败，也先把内存中的会话丢掉。
    }
    if (!mounted) return;
    await _loadProfiles(authError: '档案令牌已失效或档案已被删除，请重新解锁。');
  }

  // ------------------------------------------------------------ 档案与令牌

  Future<void> _loadProfiles({String? authError}) async {
    if (!_hasTransport) return;
    final epoch = ++_epoch;
    if (mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
        _authError = null;
        _notice = null;
      });
    }
    try {
      final result = await _call('list_profiles', {});
      if (!mounted || epoch != _epoch) return;
      final raw = result is Map<String, dynamic> ? result['profiles'] : null;
      final profiles = <CinemaProfile>[];
      if (raw is List) {
        for (final entry in raw) {
          if (entry is Map<String, dynamic>) {
            profiles.add(CinemaProfile.fromJson(entry));
          }
        }
      }
      setState(() {
        _loading = false;
        _profiles = profiles;
        _creating = profiles.isEmpty;
        _selectedProfileId = profiles.any((p) => p.id == _selectedProfileId)
            ? _selectedProfileId
            : (profiles.isEmpty ? null : profiles.first.id);
        _authError = authError;
      });
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      if (_cinemaUnsupportedError(error)) {
        setState(() {
          _loading = false;
          _unsupported = true;
          _profiles = const [];
        });
      } else {
        setState(() {
          _loading = false;
          _loadError = _cinemaErrorText(error);
          _authError = authError;
        });
      }
    }
  }

  Future<void> _retry() async {
    if (_busy) return;
    setState(() {
      _unsupported = false;
      _loadError = null;
      _authError = null;
    });
    await _loadProfiles();
  }

  void _selectProfile(CinemaProfile profile) {
    if (_busy || _selectedProfileId == profile.id) return;
    _pin.clear();
    setState(() {
      _selectedProfileId = profile.id;
      _authError = null;
    });
  }

  void _toggleCreating(bool creating) {
    if (_busy) return;
    _pin.clear();
    _name.clear();
    setState(() {
      _creating = creating;
      _authError = null;
    });
  }

  Future<void> _createProfile() async {
    if (_busy) return;
    final name = _name.text.trim();
    final pin = _pin.text.trim();
    if (name.isEmpty || name.length > 24) {
      setState(() => _authError = '档案名称需为 1–24 个字符');
      return;
    }
    if (pin.isNotEmpty && !RegExp(r'^\d{4,8}$').hasMatch(pin)) {
      setState(() => _authError = 'PIN 需为 4–8 位数字，或留空');
      return;
    }
    final request = <String, Object?>{'name': name};
    if (pin.isNotEmpty) request['pin'] = pin;
    await _authenticate('create_profile', request);
  }

  Future<void> _unlockProfile(CinemaProfile profile) async {
    if (_busy) return;
    final pin = _pin.text.trim();
    if (profile.hasPin && !RegExp(r'^\d{4,8}$').hasMatch(pin)) {
      setState(() => _authError = '请输入 4–8 位数字 PIN');
      return;
    }
    if (!profile.hasPin &&
        pin.isNotEmpty &&
        !RegExp(r'^\d{4,8}$').hasMatch(pin)) {
      setState(() => _authError = 'PIN 需为 4–8 位数字');
      return;
    }
    final request = <String, Object?>{'id': profile.id};
    if (pin.isNotEmpty) request['pin'] = pin;
    await _authenticate('unlock_profile', request);
  }

  Future<void> _authenticate(
    String action,
    Map<String, Object?> request,
  ) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _authError = null;
    });
    try {
      final result = await _call(action, request);
      dynamic profileJson;
      var token = '';
      if (result is Map<String, dynamic>) {
        token = _cinemaText(result['token']);
        profileJson = result['profile'];
      }
      if (token.isEmpty || profileJson is! Map<String, dynamic>) {
        throw const FormatException('服务器返回了不完整的档案信息');
      }
      final profile = CinemaProfile.fromJson(profileJson);
      if (profile.id.isEmpty) {
        throw const FormatException('服务器返回了不完整的档案信息');
      }
      final session = CinemaSession(
        profileId: profile.id,
        profileName: profile.name,
        token: token,
      );
      var saved = true;
      try {
        await widget.store.saveSession(widget.address, session);
      } catch (_) {
        saved = false;
      }
      if (!mounted) return;
      _epoch++;
      _pin.clear();
      _name.clear();
      setState(() {
        _busy = false;
        _session = session;
        _revision = null;
        _progress.clear();
        _lists.clear();
        _devices = const [];
        _targetId = null;
        _statusError = null;
        _authError = null;
        _loadError = null;
        _notice = saved ? null : '已解锁，但本机安全存储不可用，档案令牌未保存；下次进入需要重新解锁。';
        _creating = false;
        _selectedProfileId = profile.id;
        _syncedOnce = false;
        _unsupported = false;
        _seekDeviceId = null;
        _seekValue = null;
        _seekAt = null;
      });
      _startTimer();
      if (widget.active) unawaited(_refreshNow());
    } catch (error) {
      if (!mounted) return;
      if (_cinemaUnsupportedError(error)) {
        setState(() {
          _busy = false;
          _unsupported = true;
        });
        return;
      }
      setState(() {
        _busy = false;
        _authError = _cinemaErrorText(error);
      });
    }
  }

  Future<void> _switchProfile() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    _stopTimer();
    _epoch++;
    setState(() {
      _busy = true;
      _session = null;
      _revision = null;
      _progress.clear();
      _lists.clear();
      _devices = const [];
      _targetId = null;
      _statusError = null;
      _syncedOnce = false;
      _notice = null;
      _authError = null;
      _loading = true;
      _pin.clear();
      _seekDeviceId = null;
      _seekValue = null;
      _seekAt = null;
    });
    var failed = false;
    try {
      await widget.store.clearSession(widget.address);
    } catch (_) {
      failed = true;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    if (failed) _showMessage('无法清除本机保存的档案令牌');
    await _loadProfiles(authError: failed ? '无法清除本机保存的档案令牌' : null);
  }

  // ------------------------------------------------------------------ 遥控

  CinemaDevice? get _targetDevice {
    for (final device in _devices) {
      if (device.id == _targetId) return device;
    }
    return null;
  }

  void _selectTarget(CinemaDevice device) {
    if (_busy) return;
    setState(() => _targetId = device.id);
  }

  Future<void> _sendCommand(
    String command, {
    required CinemaDevice device,
    Map<String, Object?> extra = const {},
  }) async {
    final session = _session;
    if (session == null || _commandBusy) return;
    if (!device.online) {
      _showMessage('${device.displayName} 当前离线');
      return;
    }
    final request = <String, Object?>{
      'token': session.token,
      'device_id': device.id,
      // 请求字段叫 command；返回的指令对象里才叫 action。
      'command': command,
      ...extra,
    };
    setState(() => _commandBusy = true);
    try {
      await _call('command', request);
      if (!mounted) return;
      setState(() => _commandBusy = false);
      unawaited(_refreshNow());
    } catch (error) {
      if (!mounted) return;
      setState(() => _commandBusy = false);
      if (_cinemaUnsupportedError(error)) {
        _markUnsupported();
        return;
      }
      if (_cinemaAuthError(error)) {
        await _expireSession();
        return;
      }
      _showMessage('遥控指令发送失败：${_cinemaErrorText(error)}');
    }
  }

  void _togglePlayback(CinemaDevice device) =>
      unawaited(_sendCommand('toggle', device: device));

  void _skip(CinemaDevice device, int seconds) => unawaited(
    _sendCommand('skip', device: device, extra: {'value': seconds}),
  );

  void _stopPlayback(CinemaDevice device) =>
      unawaited(_sendCommand('stop', device: device));

  void _seek(CinemaDevice device, double seconds) => unawaited(
    _sendCommand('seek', device: device, extra: {'value': seconds.round()}),
  );

  void _openOnTarget(CinemaProgress row) {
    final target = _targetDevice;
    if (target == null) {
      _showMessage('请先选择一台 Apple TV 或 Mac');
      return;
    }
    if (!target.online) {
      _showMessage('所选设备当前离线，无法续播');
      return;
    }
    if (_commandBusy) return;
    unawaited(
      _sendCommand(
        'open',
        device: target,
        extra: {
          'key': row.key,
          'value': row.time,
          'title': row.title,
          'server_id': row.serverId,
          'path': row.path,
        },
      ),
    );
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  // ------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    if (!_hasTransport) {
      return const _CinemaNotice(
        icon: Icons.movie_filter_outlined,
        title: '影院协同需要连接服务器',
        body: '离线演示不连接服务器。连接星巡服务器后，即可遥控 Apple TV 与 Mac，并同步观看进度。',
      );
    }
    if (_unsupported) return _unsupportedView();
    if (_session != null) return _remoteView();
    return _authView();
  }

  Widget _unsupportedView() => ListView(
    padding: const EdgeInsets.fromLTRB(24, 48, 24, 32),
    children: [
      const Icon(Icons.system_update_alt, size: 56, color: Color(0xff8aa0bd)),
      const SizedBox(height: 16),
      const Text(
        '此服务器未启用多设备协同，请升级服务端',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w700,
          color: navy,
        ),
      ),
      const SizedBox(height: 8),
      const Text(
        '升级后返回本页并点击「重试」，即可使用影院遥控与同步进度。本机记录与单服务器播放不受影响。',
        textAlign: TextAlign.center,
        style: TextStyle(height: 1.5, color: Color(0xff526680)),
      ),
      const SizedBox(height: 20),
      Center(
        child: OutlinedButton.icon(
          onPressed: _retry,
          icon: const Icon(Icons.refresh),
          label: const Text('重试'),
        ),
      ),
    ],
  );

  Widget _authErrorText() => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      _authError ?? '',
      key: const ValueKey('cinema-error'),
      style: TextStyle(color: Theme.of(context).colorScheme.error),
    ),
  );

  Widget _noticeText() => Padding(
    padding: const EdgeInsets.only(top: 4, bottom: 8),
    child: Text(
      _notice ?? '',
      key: const ValueKey('cinema-notice'),
      style: const TextStyle(fontSize: 12, color: Color(0xff8a5a00)),
    ),
  );

  Widget _banner(String message) => Container(
    margin: const EdgeInsets.only(top: 8),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    decoration: BoxDecoration(
      color: const Color(0xffffecec),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text(
      message,
      style: TextStyle(
        fontSize: 13,
        color: Theme.of(context).colorScheme.error,
      ),
    ),
  );

  Widget _authView() {
    final children = <Widget>[
      Row(
        children: [
          const Icon(Icons.movie_outlined, color: blue, size: 28),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              '影院协同',
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: navy,
              ),
            ),
          ),
          IconButton(
            tooltip: '重新载入档案',
            onPressed: _loading ? null : _retry,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      const Text(
        '在 iPhone 上遥控 Apple TV 与 Mac，并从上次的进度继续播放。',
        style: TextStyle(color: Color(0xff526680)),
      ),
      const SizedBox(height: 16),
    ];
    if (_loadError != null) {
      children.addAll([
        _banner('无法读取观影档案：$_loadError'),
        const SizedBox(height: 12),
        FilledButton(onPressed: _retry, child: const Text('重试')),
      ]);
    } else if (_loading && _profiles.isEmpty) {
      children.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    } else if (_creating || _profiles.isEmpty) {
      children.addAll(_createForm());
    } else {
      children.addAll(_unlockForm());
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: children,
    );
  }

  List<Widget> _createForm() => [
    Text(_profiles.isEmpty ? '创建观影档案' : '新建观影档案', style: heading),
    const SizedBox(height: 4),
    const Text(
      '使用同一个档案，就能在 iPhone 上看到 NAS 保存的收藏、最近观看与播放进度。',
      style: _cinemaHintStyle,
    ),
    const SizedBox(height: 12),
    TextField(
      key: const ValueKey('cinema-name'),
      controller: _name,
      enabled: !_busy,
      maxLength: 24,
      textInputAction: TextInputAction.next,
      decoration: const InputDecoration(
        labelText: '档案名称',
        hintText: '例如：客厅',
        prefixIcon: Icon(Icons.badge_outlined),
        counterText: '',
      ),
    ),
    TextField(
      key: const ValueKey('cinema-pin'),
      controller: _pin,
      enabled: !_busy,
      obscureText: true,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      keyboardType: TextInputType.number,
      maxLength: 8,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _createProfile(),
      decoration: const InputDecoration(
        labelText: 'PIN（选填）',
        helperText: '4–8 位数字；设置后切换档案时需要输入',
        prefixIcon: Icon(Icons.lock_outline),
        counterText: '',
      ),
    ),
    if (_authError != null) _authErrorText(),
    if (_notice != null) _noticeText(),
    const SizedBox(height: 8),
    FilledButton(
      key: const ValueKey('cinema-create'),
      onPressed: _busy ? null : _createProfile,
      child: Text(_busy ? '正在创建…' : '创建档案'),
    ),
    if (_profiles.isNotEmpty) ...[
      const SizedBox(height: 8),
      TextButton(
        onPressed: _busy ? null : () => _toggleCreating(false),
        child: const Text('返回档案列表'),
      ),
    ],
  ];

  List<Widget> _unlockForm() {
    final selected = _profiles
        .where((profile) => profile.id == _selectedProfileId)
        .firstOrNull;
    return [
      const Text('选择观影档案', style: heading),
      const SizedBox(height: 4),
      const Text(
        '解锁后，这台 iPhone 会以「iPhone」设备加入协同，可遥控同一档案下的 Apple TV 与 Mac。',
        style: _cinemaHintStyle,
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final profile in _profiles)
            ChoiceChip(
              key: ValueKey('cinema-profile-${profile.id}'),
              avatar: profile.hasPin
                  ? const Icon(Icons.lock_outline, size: 16)
                  : null,
              label: Text(profile.displayName),
              selected: profile.id == _selectedProfileId,
              onSelected: _busy ? null : (_) => _selectProfile(profile),
            ),
        ],
      ),
      const SizedBox(height: 12),
      if (selected != null && selected.hasPin)
        TextField(
          key: const ValueKey('cinema-pin'),
          controller: _pin,
          enabled: !_busy,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          keyboardType: TextInputType.number,
          maxLength: 8,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _unlockProfile(selected),
          decoration: const InputDecoration(
            labelText: '档案 PIN',
            hintText: '4–8 位数字',
            prefixIcon: Icon(Icons.lock_outline),
            counterText: '',
          ),
        )
      else if (selected != null)
        const Padding(
          padding: EdgeInsets.only(bottom: 4),
          child: Text('此档案未设置 PIN，直接解锁即可。', style: _cinemaHintStyle),
        ),
      if (_authError != null) _authErrorText(),
      if (_notice != null) _noticeText(),
      const SizedBox(height: 8),
      FilledButton(
        key: const ValueKey('cinema-unlock'),
        onPressed: _busy || selected == null
            ? null
            : () => _unlockProfile(selected),
        child: Text(_busy ? '正在解锁…' : '解锁'),
      ),
      const SizedBox(height: 8),
      TextButton(
        onPressed: _busy ? null : () => _toggleCreating(true),
        child: const Text('新建观影档案'),
      ),
      TextButton(onPressed: _busy ? null : _retry, child: const Text('刷新档案列表')),
    ];
  }

  Widget _statusPill(bool online) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: online ? const Color(0xffe2f5ee) : const Color(0xffeeeef2),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: online ? green : Colors.grey,
          ),
        ),
        const SizedBox(width: 4),
        Text(
          online ? '在线' : '离线',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: online ? green : Colors.grey.shade700,
          ),
        ),
      ],
    ),
  );

  Widget _deviceCard(CinemaDevice device) {
    final state = device.state;
    final enabled = device.online && state != null && !_commandBusy;
    final duration =
        state != null && state.duration.isFinite && state.duration > 0
        ? state.duration
        : 0.0;
    final max = duration > 0 ? duration : 1.0;
    final preview =
        _seekDeviceId == device.id &&
        _seekValue != null &&
        _seekAt != null &&
        DateTime.now().difference(_seekAt!) < const Duration(seconds: 4);
    final sliderValue = (preview ? _seekValue! : (state?.safeTime ?? 0.0))
        .clamp(0.0, max)
        .toDouble();
    return Card(
      key: ValueKey('cinema-device-${device.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      color: Colors.white,
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  device.kind == 'tv' ? Icons.tv : Icons.laptop_mac,
                  size: 20,
                  color: navy,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    device.displayName,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: navy,
                    ),
                  ),
                ),
                _statusPill(device.online),
              ],
            ),
            const SizedBox(height: 2),
            Text(
              device.kindLabel,
              style: const TextStyle(fontSize: 12, color: Color(0xff526680)),
            ),
            if (state == null) ...[
              const SizedBox(height: 10),
              Text(
                device.online ? '当前未在播放。可从下方「继续观看」选择影片续播。' : '设备离线，暂时无法遥控。',
                style: _cinemaHintStyle,
              ),
            ] else ...[
              const SizedBox(height: 10),
              Text(
                state.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: navy,
                ),
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  key: ValueKey('cinema-progress-${device.id}'),
                  value: state.fraction,
                  minHeight: 6,
                  backgroundColor: const Color(0xffe5ecf7),
                  color: blue,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Text(
                    _cinemaClock(state.time),
                    key: ValueKey('cinema-time-${device.id}'),
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xff526680),
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _cinemaClock(state.duration),
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xff526680),
                    ),
                  ),
                ],
              ),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(trackHeight: 3),
                child: Slider(
                  key: ValueKey('cinema-slider-${device.id}'),
                  value: sliderValue,
                  max: max,
                  onChanged: enabled
                      ? (value) => setState(() {
                          _seekDeviceId = device.id;
                          _seekValue = value;
                          _seekAt = DateTime.now();
                        })
                      : null,
                  onChangeEnd: enabled
                      ? (value) {
                          setState(() {
                            _seekDeviceId = device.id;
                            _seekValue = value;
                            _seekAt = DateTime.now();
                          });
                          _seek(device, value);
                        }
                      : null,
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  IconButton(
                    key: ValueKey('cinema-back-${device.id}'),
                    tooltip: '后退 10 秒',
                    onPressed: enabled ? () => _skip(device, -10) : null,
                    icon: const Icon(Icons.replay_10),
                  ),
                  IconButton(
                    key: ValueKey('cinema-toggle-${device.id}'),
                    tooltip: state.playing ? '暂停' : '播放',
                    onPressed: enabled ? () => _togglePlayback(device) : null,
                    icon: Icon(
                      state.playing
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled,
                      size: 34,
                      color: enabled ? blue : null,
                    ),
                  ),
                  IconButton(
                    key: ValueKey('cinema-forward-${device.id}'),
                    tooltip: '前进 10 秒',
                    onPressed: enabled ? () => _skip(device, 10) : null,
                    icon: const Icon(Icons.forward_10),
                  ),
                  IconButton(
                    key: ValueKey('cinema-stop-${device.id}'),
                    tooltip: '停止播放',
                    onPressed: enabled ? () => _stopPlayback(device) : null,
                    icon: const Icon(Icons.stop_circle_outlined),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _targetPicker() {
    if (_devices.isEmpty) return const SizedBox.shrink();
    final target = _targetDevice;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Text('续播到', style: _cinemaHintStyle),
              for (final device in _devices)
                ChoiceChip(
                  key: ValueKey('cinema-target-${device.id}'),
                  label: Text(
                    '${device.displayName}${device.online ? '' : '（离线）'}',
                  ),
                  selected: device.id == _targetId,
                  onSelected: _busy ? null : (_) => _selectTarget(device),
                ),
            ],
          ),
          if (target != null && !target.online)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(
                '所选设备当前离线，无法续播；请先让 Apple TV 或 Mac 上线。',
                style: TextStyle(fontSize: 12, color: Colors.red),
              ),
            ),
        ],
      ),
    );
  }

  Widget _progressCard(CinemaProgress row) {
    final target = _targetDevice;
    final canOpen = target != null && target.online && !_commandBusy;
    return Card(
      key: ValueKey('cinema-progress-card-${row.key}'),
      margin: const EdgeInsets.only(top: 8),
      color: Colors.white,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: InkWell(
        onTap: canOpen ? () => _openOnTarget(row) : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
          child: Row(
            children: [
              SizedBox(
                width: 42,
                height: 42,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    CircularProgressIndicator(
                      value: row.fraction,
                      strokeWidth: 4,
                      backgroundColor: const Color(0xffe5ecf7),
                      color: blue,
                    ),
                    Icon(
                      canOpen ? Icons.play_arrow : Icons.movie_outlined,
                      size: 20,
                      color: navy,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      row.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: navy,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${_cinemaClock(row.time)} / ${_cinemaClock(row.duration)} · 已看 ${(row.fraction * 100).round()}%',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xff526680),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: target == null
                    ? '请先选择续播设备'
                    : (target.online
                          ? '在 ${target.displayName} 上续播'
                          : '所选设备离线'),
                child: Icon(
                  Icons.play_circle_outline,
                  color: canOpen ? blue : Colors.grey,
                  size: 28,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _listSection(String kind, String title, IconData icon) {
    final entries =
        _lists.values
            .where((entry) => !entry.removed && entry.kind == kind)
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    const limit = 6;
    final shown = entries.take(limit).toList();
    return [
      const SizedBox(height: 16),
      Row(
        children: [
          Icon(icon, size: 18, color: navy),
          const SizedBox(width: 6),
          Text(title, style: heading),
          const SizedBox(width: 8),
          if (entries.isNotEmpty)
            Text(
              '${entries.length}',
              style: const TextStyle(fontSize: 12, color: Color(0xff526680)),
            ),
        ],
      ),
      const SizedBox(height: 6),
      if (entries.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(_syncedOnce ? '暂无内容' : '正在同步…', style: _cinemaHintStyle),
        )
      else
        Card(
          margin: EdgeInsets.zero,
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            children: [
              for (final entry in shown)
                ListTile(
                  key: ValueKey('cinema-list-${entry.kind}-${entry.key}'),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                  leading: Icon(
                    kind == 'favorites'
                        ? Icons.favorite
                        : kind == 'later'
                        ? Icons.watch_later_outlined
                        : Icons.history,
                    size: 18,
                    color: blue,
                  ),
                  title: Text(
                    entry.displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 14, color: navy),
                  ),
                  subtitle: entry.detail.isEmpty
                      ? null
                      : Text(
                          entry.detail,
                          style: const TextStyle(fontSize: 12),
                        ),
                ),
              if (entries.length > shown.length)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '还有 ${entries.length - shown.length} 项未显示',
                    style: _cinemaHintStyle,
                  ),
                ),
            ],
          ),
        ),
    ];
  }

  Widget _remoteView() {
    final session = _session!;
    final profileName = session.profileName.isEmpty
        ? '观影档案'
        : session.profileName;
    final profile = _profiles
        .where((candidate) => candidate.id == session.profileId)
        .firstOrNull;
    final progress = _progress.values.where((row) => !row.removed).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return ListView(
      key: const ValueKey('cinema-remote'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        Row(
          children: [
            CircleAvatar(
              radius: 20,
              backgroundColor: (profile?.swatch ?? const Color(0xfff2b24c))
                  .withValues(alpha: .25),
              child: Text(
                profile?.initial ??
                    (profileName.isEmpty
                        ? '?'
                        : String.fromCharCode(profileName.runes.first)),
                style: const TextStyle(
                  color: navy,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    profileName,
                    key: const ValueKey('cinema-profile-name'),
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: navy,
                    ),
                  ),
                  const Text(
                    '同一观影档案 · 自动同步',
                    style: TextStyle(fontSize: 12, color: Color(0xff526680)),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: '立即刷新',
              onPressed: _refreshNow,
              icon: const Icon(Icons.refresh),
            ),
            TextButton.icon(
              onPressed: _busy ? null : _switchProfile,
              icon: const Icon(Icons.swap_horiz, size: 18),
              label: const Text('切换档案'),
            ),
          ],
        ),
        if (_notice != null) _noticeText(),
        if (_statusError != null) _banner('同步失败：$_statusError'),
        if (!_syncedOnce && _statusError == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: LinearProgressIndicator(),
          ),
        const SizedBox(height: 8),
        const Text('遥控设备', style: heading),
        const SizedBox(height: 6),
        if (_devices.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              _syncedOnce
                  ? '没有可遥控的 Apple TV 或 Mac。请确认设备已用同一档案在线登录。'
                  : '正在查找可遥控的设备…',
              style: _cinemaHintStyle,
            ),
          ),
        for (final device in _devices) _deviceCard(device),
        const SizedBox(height: 16),
        const Text('继续观看', style: heading),
        const SizedBox(height: 4),
        if (progress.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text(
              _syncedOnce
                  ? '还没有同步的观看进度。在 Apple TV 上播放影片后，这里会出现续播入口。'
                  : '正在同步观看进度…',
              style: _cinemaHintStyle,
            ),
          )
        else ...[
          _targetPicker(),
          for (final row in progress) _progressCard(row),
        ],
        ..._listSection('favorites', '我的收藏', Icons.favorite_border),
        ..._listSection('later', '稍后观看', Icons.watch_later_outlined),
        ..._listSection('watched', '最近观看', Icons.history),
      ],
    );
  }
}
