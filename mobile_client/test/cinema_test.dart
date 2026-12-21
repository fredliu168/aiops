import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/main.dart';

const _address = 'https://cinema.example.test';
final _token = 'ab' * 32;

typedef _Handler = Object? Function(Json request);

Map<String, Object?> _profile(String id, String name, {bool hasPin = false}) =>
    {
      'id': id,
      'name': name,
      'color': '#F2B24C',
      'has_pin': hasPin,
      'created_at': 1,
      'updated_at': 1,
    };

Map<String, Object?> _device(
  String id,
  String name,
  String kind, {
  bool online = true,
  Map<String, Object?>? state,
}) => {
  'id': id,
  'name': name,
  'kind': kind,
  'online': online,
  'last_seen': 1000,
  'state': state,
};

Map<String, Object?> _playing(
  String title, {
  double time = 120,
  double duration = 3600,
  bool playing = true,
}) => {
  'key': 'imdb:tt-$title',
  'title': title,
  'server_id': 'nas-main',
  'path': '/movies/$title.mkv',
  'time': time,
  'duration': duration,
  'playing': playing,
};

Map<String, Object?> _progressRow(
  String key,
  String title, {
  double time = 1800,
  double duration = 7200,
  bool removed = false,
  String serverId = 'nas-main',
  String path = '/movies/inception.mkv',
  int updatedAt = 100,
}) => {
  'key': key,
  'time': time,
  'duration': duration,
  'completed': false,
  'server_id': serverId,
  'path': path,
  'title': title,
  'year': 2010,
  'updated_at': updatedAt,
  'removed': removed,
};

Map<String, Object?> _listRow(
  String key,
  String kind,
  String title, {
  bool removed = false,
  int updatedAt = 100,
}) => {
  'key': key,
  'kind': kind,
  'removed': removed,
  'updated_at': updatedAt,
  'item': {
    'title': title,
    'year': 2024,
    'server_id': 'nas-main',
    'path': '/$kind/$key',
  },
};

Map<String, Object?> _sync({
  List<Map<String, Object?>> progress = const [],
  List<Map<String, Object?>> lists = const [],
  int revision = 1,
  bool reset = false,
  Map<String, Object?>? profile,
}) => {
  'profile': profile,
  'revision': revision,
  'reset': reset,
  'progress': progress,
  'lists': lists,
};

/// 内存里的影院服务端。记录每次加密调用的外层形状，可逐 action 注入响应或错误。
class _FakeCinema {
  _FakeCinema({
    List<Map<String, Object?>>? profiles,
    List<Map<String, Object?>>? devices,
    Map<String, Object?>? sync,
  }) : profiles = profiles ?? [],
       devices = devices ?? [],
       sync = sync ?? _sync();

  final List<Map<String, Object?>> calls = [];
  List<Map<String, Object?>> profiles;
  List<Map<String, Object?>> devices;
  Map<String, Object?> sync;
  _Handler? onSync, onList, onUnlock, onCommand;
  Object? createError;
  Object? commandError;

  final Json created = {};
  final List<Json> unlocked = [];
  final List<Json> heartbeats = [];
  final List<Json> syncRequests = [];
  final List<Json> commandRequests = [];

  int get revision => (sync['revision'] as num?)?.toInt() ?? 0;

  List<Json> requestsOf(String action) => [
    for (final call in calls)
      if ((call['request'] as Map)['action'] == action)
        (call['request'] as Map).cast<String, dynamic>(),
  ];

  Future<dynamic> call(Map<String, Object?> operation) async {
    calls.add(operation);
    final raw = operation['request'];
    // 不用 expect：刷新可能从生命周期回调的异步续体中触发，那里不能嵌套 guarded expect。
    if (operation['op'] != 'cinema' || raw is! Map<String, Object?>) {
      throw StateError('非影院调用：$operation');
    }
    final request = raw.cast<String, dynamic>();
    switch (request['action']) {
      case 'list_profiles':
        final custom = onList;
        if (custom != null) return custom(request);
        return {'profiles': profiles};
      case 'create_profile':
        if (createError != null) throw createError!;
        final index = profiles.length + 1;
        final profile = {
          ..._profile(
            'p$index',
            (request['name'] as String?) ?? '',
            hasPin: request['pin'] != null,
          ),
          'name': request['name'],
          'has_pin': request['pin'] != null,
        };
        created
          ..clear()
          ..addAll(request);
        profiles = [...profiles, profile];
        return {'profile': profile, 'token': _token, 'revision': revision};
      case 'unlock_profile':
        final custom = onUnlock;
        final profile = profiles.firstWhere(
          (candidate) => candidate['id'] == request['id'],
          orElse: () => throw StateError('档案不存在'),
        );
        if (custom != null) return custom(request);
        unlocked.add(request);
        return {'profile': profile, 'token': _token, 'revision': revision};
      case 'heartbeat':
        heartbeats.add(request);
        return {'revision': revision, 'commands': [], 'server_time': 1000};
      case 'devices':
        return {'devices': devices, 'server_time': 1000};
      case 'sync':
        syncRequests.add(request);
        final custom = onSync;
        if (custom != null) return custom(request);
        return {...sync, 'revision': revision};
      case 'command':
        commandRequests.add(request);
        if (commandError != null) throw commandError!;
        final custom = onCommand;
        if (custom != null) return custom(request);
        return {
          'command': {
            'id': 'cmd${commandRequests.length}',
            'action': request['command'],
            'created_at': 1,
            'expires_at': 2,
          },
        };
      default:
        throw StateError('意外的影院操作：${request['action']}');
    }
  }
}

Future<void> _pumpCinema(
  WidgetTester tester,
  _FakeCinema fake, {
  bool active = true,
  Duration interval = const Duration(seconds: 5),
}) async {
  tester.view.physicalSize = const Size(430, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: CinemaRemote(
          call: fake.call,
          address: _address,
          active: active,
          refreshInterval: interval,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  testWidgets('没有档案时创建档案，PIN 只随创建请求发送、不落盘，随后进入遥控页', (tester) async {
    final fake = _FakeCinema(
      devices: [_device('tv-1', '客厅 Apple TV', 'tv', state: _playing('星际穿越'))],
      sync: _sync(revision: 5, reset: true),
    );
    await _pumpCinema(tester, fake);
    expect(find.text('创建观影档案'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('cinema-name')), '客厅');
    await tester.enterText(find.byKey(const ValueKey('cinema-pin')), '1234');
    await _tapKey(tester, 'cinema-create');

    expect(fake.created['name'], '客厅');
    expect(fake.created['pin'], '1234');
    expect(find.text('遥控设备'), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-profile-name')), findsOneWidget);
    expect(find.text('客厅'), findsWidgets);
    expect(find.text('星际穿越'), findsOneWidget);

    // 只有首次同步：心跳以 iPhone 身份上报，携带稳定的设备 ID。
    expect(fake.heartbeats, hasLength(1));
    final reported = fake.heartbeats.single['device'] as Map;
    expect(reported['kind'], 'iphone');
    expect(reported['name'], 'iPhone');
    expect((reported['id'] as String).length, inInclusiveRange(1, 64));
    expect(fake.syncRequests.single['since'], isNull);

    final session = await const CinemaStore().loadSession(_address);
    expect(session?.profileId, 'p1');
    expect(session?.profileName, '客厅');
    expect(session?.token, _token);
    final stored = await const FlutterSecureStorage().readAll();
    expect(stored, hasLength(2));
    for (final value in stored.values) {
      final json = jsonDecode(value) as Map<String, dynamic>;
      expect(json.containsKey('pin'), isFalse);
      expect(json.values, isNot(contains('1234')));
    }
    // PIN 输入框已从页面移除。
    expect(find.byKey(const ValueKey('cinema-pin')), findsNothing);
    await _unmount(tester);
  });

  testWidgets('PIN 留空时创建请求不带 pin，无 PIN 档案可以直接解锁', (tester) async {
    final fake = _FakeCinema(sync: _sync(revision: 1, reset: true));
    await _pumpCinema(tester, fake);
    await tester.enterText(find.byKey(const ValueKey('cinema-name')), '书房');
    await _tapKey(tester, 'cinema-create');
    expect(fake.created.containsKey('pin'), isFalse);
    expect(find.text('遥控设备'), findsOneWidget);
    await _unmount(tester);

    FlutterSecureStorage.setMockInitialValues({});
    final other = _FakeCinema(
      profiles: [_profile('p1', '妈妈')],
      sync: _sync(revision: 1, reset: true),
    );
    await _pumpCinema(tester, other);
    expect(find.text('选择观影档案'), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-pin')), findsNothing);
    await _tapKey(tester, 'cinema-unlock');
    expect(other.unlocked.single['id'], 'p1');
    expect(other.unlocked.single.containsKey('pin'), isFalse);
    expect(find.text('遥控设备'), findsOneWidget);
    await _unmount(tester);
  });

  testWidgets('带 PIN 档案：空 PIN 被拦截，PIN 错误留在解锁页，成功后进入遥控页；切换档案清除令牌', (
    tester,
  ) async {
    final fake = _FakeCinema(
      profiles: [_profile('p1', '爸爸', hasPin: true)],
      devices: [
        _device('tv-1', 'Apple TV · 客厅', 'tv', state: _playing('测试影片')),
      ],
      sync: _sync(revision: 3, reset: true),
    );
    fake.onUnlock = (request) {
      if (request['pin'] != '4321') throw StateError('PIN 不正确');
      fake.unlocked.add(request);
      return {'profile': fake.profiles.first, 'token': _token, 'revision': 3};
    };
    await _pumpCinema(tester, fake);
    expect(find.text('选择观影档案'), findsOneWidget);
    expect(find.text('爸爸'), findsOneWidget);

    await _tapKey(tester, 'cinema-unlock');
    expect(find.textContaining('4–8 位数字 PIN'), findsOneWidget);
    expect(fake.unlocked, isEmpty);

    await tester.enterText(find.byKey(const ValueKey('cinema-pin')), '0000');
    await _tapKey(tester, 'cinema-unlock');
    expect(find.textContaining('PIN 不正确'), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-error')), findsOneWidget);
    expect(find.text('选择观影档案'), findsOneWidget);
    expect(await const CinemaStore().loadSession(_address), isNull);

    // 保留在解锁页的 PIN 输入框可以继续修改并重试。
    await tester.enterText(find.byKey(const ValueKey('cinema-pin')), '4321');
    await _tapKey(tester, 'cinema-unlock');
    expect(fake.unlocked.single['id'], 'p1');
    expect(fake.unlocked.single['pin'], '4321');
    expect(find.text('遥控设备'), findsOneWidget);
    expect((await const CinemaStore().loadSession(_address))?.token, _token);
    expect(find.byKey(const ValueKey('cinema-pin')), findsNothing);

    await tester.tap(find.text('切换档案'));
    await tester.pumpAndSettle();
    expect(find.text('选择观影档案'), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-pin')), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-remote')), findsNothing);
    expect(await const CinemaStore().loadSession(_address), isNull);
    // 切换后停止轮询。
    final heartbeats = fake.heartbeats.length;
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(fake.heartbeats.length, heartbeats);
    await _unmount(tester);
  });

  testWidgets('设备列表只保留可遥控的 Apple TV；离线设备控件禁用；在线设备发送 toggle/skip/seek/stop', (
    tester,
  ) async {
    await const CinemaStore().saveSession(
      _address,
      const CinemaSession(profileId: 'p1', profileName: '客厅', token: 'x'),
    );
    final fake = _FakeCinema(
      profiles: [_profile('p1', '客厅')],
      devices: [
        _device(
          'apple-tv-1',
          'Apple TV · 客厅',
          'tv',
          state: _playing('星际穿越', time: 120, duration: 3600),
        ),
        _device(
          'apple-tv-2',
          'Apple TV · 卧室',
          'tv',
          online: false,
          state: _playing('旧片', time: 30, duration: 100),
        ),
        _device('mac-1', 'Mac · 书房', 'mac'),
        _device('iphone-1', '我的 iPhone', 'iphone'),
        _device('web-1', '浏览器', 'web'),
      ],
      sync: _sync(revision: 4, reset: true),
    );
    await _pumpCinema(tester, fake);
    // 会话里存的是占位 token；用假服务只关心使用的是会话里的 token。
    expect(find.text('Apple TV · 客厅'), findsOneWidget);
    expect(find.text('Apple TV · 卧室'), findsOneWidget);
    expect(find.text('Mac · 书房'), findsNothing);
    expect(find.text('我的 iPhone'), findsNothing);
    expect(find.text('浏览器'), findsNothing);
    expect(find.text('星际穿越'), findsOneWidget);
    expect(find.text('02:00'), findsOneWidget);
    expect(find.text('1:00:00'), findsOneWidget);

    // 离线 Apple TV：所有控件禁用，即使还带着旧的播放快照。
    for (final key in [
      'cinema-back-apple-tv-2',
      'cinema-toggle-apple-tv-2',
      'cinema-forward-apple-tv-2',
      'cinema-stop-apple-tv-2',
    ]) {
      expect(
        tester.widget<IconButton>(find.byKey(ValueKey(key))).onPressed,
        isNull,
        reason: key,
      );
    }
    final offlineSlider = tester.widget<Slider>(
      find.byKey(const ValueKey('cinema-slider-apple-tv-2')),
    );
    expect(offlineSlider.onChanged, isNull);
    expect(offlineSlider.onChangeEnd, isNull);

    await _tapKey(tester, 'cinema-toggle-apple-tv-1');
    await _tapKey(tester, 'cinema-back-apple-tv-1');
    await _tapKey(tester, 'cinema-forward-apple-tv-1');
    await _tapKey(tester, 'cinema-stop-apple-tv-1');

    final onlineSlider = tester.widget<Slider>(
      find.byKey(const ValueKey('cinema-slider-apple-tv-1')),
    );
    expect(onlineSlider.value, 120);
    onlineSlider.onChangeEnd!(900);
    await tester.pumpAndSettle();

    expect(fake.commandRequests.map((request) => request['command']).toList(), [
      'toggle',
      'skip',
      'skip',
      'stop',
      'seek',
    ]);
    for (final request in fake.commandRequests) {
      // 外层 action 固定为 command；真正的指令名放在请求字段 command 里。
      expect(request['action'], 'command');
      expect(request['command'], isA<String>());
      expect(request['command'], isNot('command'));
      expect(request['token'], 'x');
      expect(request['device_id'], 'apple-tv-1');
    }
    expect(fake.commandRequests[1]['value'], -10);
    expect(fake.commandRequests[2]['value'], 10);
    expect(fake.commandRequests[4]['value'], 900);

    // 心跳、sync 都带 iphone 设备；首次同步后带 since 修订号。
    final reported = fake.heartbeats.first['device'] as Map;
    expect(reported['kind'], 'iphone');
    expect((reported['id'] as String).length, inInclusiveRange(1, 64));
    expect(fake.syncRequests.last['since'], 4);
    expect((fake.syncRequests.last['device'] as Map)['kind'], 'iphone');
    // 设备 ID 在同一服务器上保持稳定。
    expect(
      {for (final beat in fake.heartbeats) (beat['device'] as Map)['id']},
      {(fake.heartbeats.first['device'] as Map)['id']},
    );
    await _unmount(tester);
  });

  testWidgets('继续观看来自同步进度：选择设备后点击条目发送 open；收藏、稍后观看、最近观看忽略墓碑', (tester) async {
    await const CinemaStore().saveSession(
      _address,
      CinemaSession(profileId: 'p1', profileName: '客厅', token: _token),
    );
    final fake = _FakeCinema(
      profiles: [_profile('p1', '客厅')],
      devices: [
        _device(
          'tv-1',
          'Apple TV · 客厅',
          'tv',
          state: _playing('正在播放', time: 60, duration: 200, playing: false),
        ),
        _device('tv-2', 'Apple TV · 卧室', 'tv', online: false),
      ],
      sync: _sync(
        revision: 7,
        reset: true,
        progress: [
          _progressRow(
            'imdb:tt1375666',
            '盗梦空间',
            time: 1830,
            duration: 8880,
            serverId: 'nas-a',
            path: '/movies/inception.mkv',
            updatedAt: 200,
          ),
          _progressRow('imdb:tt0001', '已删除进度', removed: true),
        ],
        lists: [
          _listRow('fav-1', 'favorites', '三体', updatedAt: 200),
          _listRow('fav-3', 'favorites', '已取消收藏', removed: true),
          _listRow('later-1', 'later', '沙丘'),
          _listRow('watched-1', 'watched', '流浪地球 2'),
          _listRow('watched-2', 'watched', '已删除的历史', removed: true),
        ],
      ),
    );
    await _pumpCinema(tester, fake);

    expect(find.text('盗梦空间'), findsOneWidget);
    expect(find.text('已删除进度'), findsNothing);
    expect(find.text('30:30 / 2:28:00 · 已看 21%'), findsOneWidget);
    expect(find.text('三体'), findsOneWidget);
    expect(find.text('已取消收藏'), findsNothing);
    expect(find.text('沙丘'), findsOneWidget);
    expect(find.text('流浪地球 2'), findsOneWidget);
    expect(find.text('已删除的历史'), findsNothing);

    // 默认目标是第一台在线设备（Apple TV）。
    await tester.tap(find.text('盗梦空间'));
    await tester.pumpAndSettle();
    expect(fake.commandRequests, hasLength(1));
    var open = fake.commandRequests.single;
    expect(open['command'], 'open');
    expect(open['device_id'], 'tv-1');
    expect(open['token'], _token);
    expect(open['key'], 'imdb:tt1375666');
    expect(open['value'], 1830);
    expect(open['title'], '盗梦空间');
    expect(open['server_id'], 'nas-a');
    expect(open['path'], '/movies/inception.mkv');

    // 选中离线的 Apple TV 后，条目不可续播，也不会发指令。
    await _tapKey(tester, 'cinema-target-tv-2');
    expect(find.textContaining('所选设备当前离线'), findsOneWidget);
    final disabledCard = tester.widget<InkWell>(
      find.descendant(
        of: find.byKey(const ValueKey('cinema-progress-card-imdb:tt1375666')),
        matching: find.byType(InkWell),
      ),
    );
    expect(disabledCard.onTap, isNull);
    await tester.tap(find.text('盗梦空间'));
    await tester.pumpAndSettle();
    expect(fake.commandRequests, hasLength(1));

    // 改选在线 Apple TV 后可以再次续播。
    await _tapKey(tester, 'cinema-target-tv-1');
    await tester.tap(find.text('盗梦空间'));
    await tester.pumpAndSettle();
    expect(fake.commandRequests, hasLength(2));
    open = fake.commandRequests.last;
    expect(open['command'], 'open');
    expect(open['device_id'], 'tv-1');
    await _unmount(tester);
  });

  testWidgets('刷新带 since 修订号；reset 清空缓存、墓碑移除、片单合并，命令错误通过 SnackBar 展示', (
    tester,
  ) async {
    await const CinemaStore().saveSession(
      _address,
      CinemaSession(profileId: 'p1', profileName: '客厅', token: _token),
    );
    final fake = _FakeCinema(
      profiles: [_profile('p1', '客厅')],
      devices: [_device('tv-1', 'Apple TV · 客厅', 'tv', state: _playing('电影'))],
    );
    fake.onSync = (request) {
      if (request['since'] == null) {
        return _sync(
          revision: 7,
          reset: true,
          progress: [
            _progressRow('old', '旧电影', updatedAt: 100),
            _progressRow('keep', '保留电影', updatedAt: 90),
          ],
        );
      }
      if (request['since'] == 7) {
        return _sync(
          revision: 8,
          progress: [_progressRow('old', '旧电影', removed: true)],
          lists: [_listRow('fav-1', 'favorites', '三体')],
        );
      }
      return _sync(revision: 8);
    };
    await _pumpCinema(tester, fake, interval: const Duration(seconds: 5));
    expect(fake.syncRequests, hasLength(1));
    expect(find.text('旧电影'), findsOneWidget);
    expect(find.text('保留电影'), findsOneWidget);

    await tester.tap(find.byTooltip('立即刷新'));
    await tester.pumpAndSettle();
    expect(fake.syncRequests, hasLength(2));
    expect(fake.syncRequests[0].containsKey('since'), isFalse);
    expect(fake.syncRequests[1]['since'], 7);
    expect(find.text('旧电影'), findsNothing);
    expect(find.text('保留电影'), findsOneWidget);
    expect(find.text('三体'), findsOneWidget);

    // 周期刷新继续带最新修订号；没有变化时保留已有缓存。
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(fake.syncRequests, hasLength(3));
    expect(fake.syncRequests[2]['since'], 8);
    expect(find.text('保留电影'), findsOneWidget);
    expect(find.text('三体'), findsOneWidget);

    // 命令失败显示 SnackBar，不替换现有列表。
    fake.commandError = StateError('设备当前离线');
    await _tapKey(tester, 'cinema-toggle-tv-1');
    expect(find.textContaining('遥控指令发送失败：设备当前离线'), findsOneWidget);
    expect(find.text('保留电影'), findsOneWidget);
    await _unmount(tester);
  });

  testWidgets('仅在页面激活且应用位于前台时轮询；退到后台、切走或恢复都会暂停/重启心跳', (tester) async {
    await const CinemaStore().saveSession(
      _address,
      CinemaSession(profileId: 'p1', profileName: '客厅', token: _token),
    );
    tester.view.physicalSize = const Size(430, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final fake = _FakeCinema(
      profiles: [_profile('p1', '客厅')],
      devices: [_device('tv-1', 'Apple TV', 'tv')],
      sync: _sync(revision: 1, reset: true),
    );
    final active = ValueNotifier<bool>(true);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: active,
            builder: (context, isActive, _) => CinemaRemote(
              call: fake.call,
              address: _address,
              active: isActive,
              refreshInterval: const Duration(seconds: 1),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final initial = fake.heartbeats.length;
    expect(initial, greaterThan(0));

    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    final polling = fake.heartbeats.length;
    expect(polling, greaterThan(initial));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pumpAndSettle();
    final paused = fake.heartbeats.length;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(fake.heartbeats.length, paused);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    final resumed = fake.heartbeats.length;
    expect(resumed, greaterThan(paused));

    active.value = false;
    await tester.pumpAndSettle();
    final hidden = fake.heartbeats.length;
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(fake.heartbeats.length, hidden);

    active.value = true;
    await tester.pumpAndSettle();
    expect(fake.heartbeats.length, greaterThan(hidden));
    await _unmount(tester);
  });

  testWidgets('旧服务端返回“请求格式无效”时展示升级提示，升级后重试可回到档案页', (tester) async {
    final fake = _FakeCinema();
    fake.onList = (_) => throw StateError('请求格式无效');
    await _pumpCinema(tester, fake);
    expect(find.text('此服务器未启用多设备协同，请升级服务端'), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-create')), findsNothing);
    expect(tester.takeException(), isNull);

    fake.onList = null;
    fake.profiles = [_profile('p1', '客厅')];
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('选择观影档案'), findsOneWidget);
    expect(find.text('客厅'), findsOneWidget);
    await _unmount(tester);
  });

  testWidgets('Home 底部导航有 5 个页签，新增的影院页在离线演示下给出提示', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MobileApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('体验离线演示'));
    await tester.pumpAndSettle();
    final tabs = find.byType(NavigationDestination);
    expect(
      tester.widgetList<NavigationDestination>(tabs).map((tab) => tab.label),
      ['服务器', 'Playground', '容器', '命令行', '影院'],
    );
    await tester.tap(tabs.at(4));
    await tester.pumpAndSettle();
    expect(find.text('影院协同需要连接服务器'), findsOneWidget);
    expect(find.byKey(const ValueKey('cinema-create')), findsNothing);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });
}
