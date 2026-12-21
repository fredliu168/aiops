import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart' show MethodCall, StandardMethodCodec;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

/// 不联网的 ServerApi 替身：记录所有 cinema 请求，由 [onCall] 决定响应。
class _CinemaTestApi extends Fake implements ServerApi {
  _CinemaTestApi({required this.origin, this.onCall})
    : profile = ServerProfile(id: 'srv-1', name: '测试服务器', origin: origin);

  final String origin;
  final Future<dynamic> Function(Map<String, Object?> operation)? onCall;
  final calls = <Map<String, Object?>>[];

  @override
  final ServerProfile profile;

  @override
  Future<dynamic> call(Map<String, Object?> operation, {String prefix = ''}) {
    calls.add(operation);
    final handler = onCall;
    if (handler == null) {
      return Future<dynamic>.error(StateError('unexpected call: $operation'));
    }
    return handler(operation);
  }

  @override
  void close() {}
}

const _origin = 'https://cloud.example.com:8443/Library';
const _mediaPath = 'Movies/三体 (2023).mkv';
const _profileJson = {
  'id': 'p1',
  'name': '客厅',
  'color': '#F2B24C',
  'has_pin': true,
  'created_at': 1,
  'updated_at': 1,
};
const _token =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

Map<String, Object?> _syncReply({
  List<Map<String, Object?>> progress = const [],
}) => {
  'profile': _profileJson,
  'revision': 3,
  'reset': true,
  'progress': progress,
  'lists': <dynamic>[],
};

Map<String, Object?> _progressRow({
  required String key,
  required double time,
  required double duration,
  bool completed = false,
  bool removed = false,
  String title = '三体 (2023)',
  String path = _mediaPath,
}) => {
  'key': key,
  'time': time,
  'duration': duration,
  'completed': completed,
  'server_id': 'srv-1',
  'path': path,
  'title': title,
  'updated_at': 10,
  'removed': removed,
};

Map<String, Object?> _requestOf(Map<String, Object?> operation) =>
    Map<String, Object?>.from(operation['request'] as Map);

/// 把一份观影档案令牌放进钥匙串（键与生产代码一致）。
Future<void> _seedCredential({String origin = _origin}) async {
  final credential = CinemaCredential(
    profileId: 'p1',
    profileName: '客厅',
    token: _token,
  );
  FlutterSecureStorage.setMockInitialValues({
    CinemaStore.credentialKey(origin): jsonEncode(credential.toJson()),
  });
}

Future<void> _pump() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    CinemaPlayback.debugReset();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(CinemaPlayback.debugReset);

  group('content key parity with Apple TV', () {
    test('canonical origin matches Connection.canonicalOrigin', () {
      expect(
        cinemaCanonicalOrigin(
          'HTTPS://Cloud.Example.COM:8443/Library///?x=1#f',
        ),
        'https://cloud.example.com:8443/Library',
      );
      expect(
        cinemaCanonicalOrigin('https://example.com/'),
        'https://example.com',
      );
      expect(
        cinemaCanonicalOrigin('https://example.com///'),
        'https://example.com',
      );
      expect(
        cinemaCanonicalOrigin('  https://example.com/ops//  '),
        'https://example.com/ops',
      );
      expect(
        cinemaCanonicalOrigin('https://example.com/ops?x=1'),
        'https://example.com/ops',
      );
      expect(
        cinemaCanonicalOrigin('https://example.com/ops#top'),
        'https://example.com/ops',
      );
      // Path case stays significant; an explicit default port is preserved the
      // way URLComponents.string keeps it.
      expect(
        cinemaCanonicalOrigin('https://EXAMPLE.com:443/Ops/'),
        'https://example.com:443/Ops',
      );
      expect(
        cinemaCanonicalOrigin('http://127.0.0.1:8737/'),
        'http://127.0.0.1:8737',
      );
      expect(cinemaCanonicalOrigin('http://[::1]:8737/'), 'http://[::1]:8737');
      // Apple TV falls back to trimming slashes and lowercasing the whole text.
      expect(cinemaCanonicalOrigin(' /Some/Host/ '), 'some/host');
    });

    test('path fallback key matches the Apple TV digest vector', () {
      // sha256('https://cloud.example.com:8443/Library') 的前 16 位
      expect(
        cinemaOriginHash('https://cloud.example.com:8443/Library'),
        'd997f9f62c7cee56',
      );
      // sha256('Movies/三体 (2023).mkv') 的前 16 位
      expect(cinemaPathHash(_mediaPath), 'e312c53cd62d2f2d');
      expect(
        cinemaContentKey(
          'https://cloud.example.com:8443/Library///?x=1#f',
          _mediaPath,
        ),
        'path:d997f9f62c7cee56:e312c53cd62d2f2d',
      );
      expect(
        cinemaContentKey(
          'HTTPS://CLOUD.EXAMPLE.COM:8443/Library',
          'Movies/三体 (2023).mkv',
        ),
        'path:d997f9f62c7cee56:e312c53cd62d2f2d',
      );
    });

    test(
      'equivalent origins share a key; different paths or origins do not',
      () {
        const path = 'Movies/Interstellar.2008.1080p.mkv';
        expect(
          cinemaContentKey('https://example.com/', path),
          cinemaContentKey('HTTPS://EXAMPLE.COM', path),
        );
        expect(
          cinemaContentKey('https://example.com/ops/?a=1', path),
          cinemaContentKey('https://example.com/ops', path),
        );
        expect(
          cinemaContentKey('https://example.com', path),
          'path:100680ad546ce6a5:a49a92842dea3a6a',
        );
        expect(
          cinemaContentKey('https://example.com', path),
          isNot(cinemaContentKey('https://example.com', 'Movies/other.mkv')),
        );
        expect(
          cinemaContentKey('https://example.com', path),
          isNot(cinemaContentKey('https://example.org', path)),
        );
        // :443 is part of the canonical origin for Apple TV too, so it must not
        // silently collapse onto the port-less origin.
        expect(
          cinemaContentKey('https://example.com:443', path),
          isNot(cinemaContentKey('https://example.com', path)),
        );
      },
    );

    test(
      'path digest is literally sha256(utf8(path)) truncated to 8 bytes',
      () {
        final digest = sha256.convert(utf8.encode('a/b/c.mp4')).toString();
        expect(cinemaPathHash('a/b/c.mp4'), digest.substring(0, 16));
        expect(
          cinemaContentKey('https://example.com', 'a/b/c.mp4'),
          'path:100680ad546ce6a5:711031062097319f',
        );
      },
    );
  });

  group('progress serialization', () {
    test('completion threshold matches the Apple TV record() rule', () {
      expect(cinemaCompleted(97, 100), isTrue); // last 3 seconds
      expect(cinemaCompleted(96.9, 100), isFalse);
      expect(cinemaCompleted(980, 1000), isTrue); // last 2 %
      expect(cinemaCompleted(979, 1000), isFalse);
      expect(cinemaCompleted(7, 10), isTrue); // short clip: 3 seconds left
      expect(cinemaCompleted(6.9, 10), isFalse);
      expect(cinemaCompleted(5, 5), isTrue);
      expect(cinemaCompleted(5, 0), isFalse);
      expect(cinemaCompleted(double.nan, 100), isFalse);
      expect(cinemaCompleted(10, double.infinity), isFalse);
    });

    test(
      'progress entry uses snake_case, completion flag and optional fields',
      () {
        final done = cinemaProgressEntry(
          key: 'k',
          time: 99.5,
          duration: 100,
          completed: true,
          title: '三体',
          path: _mediaPath,
        );
        expect(done, {
          'key': 'k',
          'time': 99.5,
          'duration': 100.0,
          'completed': true,
          'remove': false,
          'title': '三体',
          'path': _mediaPath,
        });

        final partial = cinemaProgressEntry(key: 'k', time: 42, duration: 100);
        expect(partial.keys.toList(), [
          'key',
          'time',
          'duration',
          'completed',
          'remove',
        ]);
        expect(partial['time'], 42.0);
        expect(partial['completed'], isFalse);
        expect(partial['remove'], isFalse);

        final clearing = cinemaProgressEntry(
          key: 'k',
          time: 1.5,
          duration: 100,
          remove: true,
        );
        expect(clearing['remove'], isTrue);

        expect(
          cinemaProgressEntry(key: 'k', time: 1000, duration: 100)['time'],
          100.0,
        );
        expect(
          cinemaProgressEntry(key: 'k', time: -5, duration: 100)['time'],
          0.0,
        );
        expect(
          cinemaProgressEntry(key: 'k', time: 5, duration: 0)['time'],
          0.0,
        );
      },
    );

    test('cinema operations use the encrypted-call envelope', () {
      expect(cinemaOperation('list_profiles'), {
        'op': 'cinema',
        'request': {'action': 'list_profiles'},
      });
      expect(cinemaOperation('sync', {'token': 't'}), {
        'op': 'cinema',
        'request': {'action': 'sync', 'token': 't'},
      });
    });

    test('unsupported / auth errors are recognized from StateError text', () {
      expect(cinemaUnsupportedError(StateError('请求格式无效')), isTrue);
      expect(cinemaUnsupportedError(StateError('unknown op: cinema')), isTrue);
      expect(cinemaUnsupportedError(StateError('连接超时')), isFalse);
      expect(cinemaAuthError(StateError('令牌无效或已过期')), isTrue);
      expect(cinemaAuthError(StateError('network down')), isFalse);
      expect(cinemaErrorText(StateError('请求格式无效')), '请求格式无效');
    });
  });

  group('CinemaApi request mapping', () {
    late List<Map<String, Object?>> calls;
    late CinemaApi api;

    setUp(() {
      calls = [];
      api = CinemaApi((operation) async {
        calls.add(operation);
        final request = _requestOf(operation);
        return switch (request['action']) {
          'list_profiles' => {
            'profiles': [
              _profileJson,
              {..._profileJson, 'id': 'p2', 'name': '书房', 'has_pin': false},
            ],
          },
          'unlock_profile' || 'create_profile' => {
            'profile': _profileJson,
            'token': _token,
            'revision': 1,
          },
          'sync' => _syncReply(),
          'update_progress' => {
            'revision': 4,
            'progress': <dynamic>[],
            'lists': <dynamic>[],
          },
          _ => throw StateError('意外操作 $request'),
        };
      });
    });

    test('list_profiles and unlock/create map their request fields', () async {
      final profiles = await api.listProfiles();
      expect(profiles.map((p) => p.name), ['客厅', '书房']);
      expect(profiles[0].hasPin, isTrue);
      expect(profiles[1].hasPin, isFalse);
      expect(calls.last, {
        'op': 'cinema',
        'request': {'action': 'list_profiles'},
      });

      final unlocked = await api.unlockProfile('p1', pin: '1234');
      expect(unlocked.token, _token);
      expect(unlocked.profile.id, 'p1');
      expect(unlocked.credential.profileId, 'p1');
      expect(unlocked.credential.profileName, '客厅');
      expect(calls.last, {
        'op': 'cinema',
        'request': {'action': 'unlock_profile', 'id': 'p1', 'pin': '1234'},
      });

      // No PIN: the field is omitted, not sent as null/empty.
      await api.unlockProfile('p2');
      expect(_requestOf(calls.last).containsKey('pin'), isFalse);
      expect(_requestOf(calls.last), {'action': 'unlock_profile', 'id': 'p2'});

      await api.createProfile('书房', pin: '4321');
      expect(calls.last, {
        'op': 'cinema',
        'request': {'action': 'create_profile', 'name': '书房', 'pin': '4321'},
      });
      await api.createProfile('书房');
      expect(_requestOf(calls.last).containsKey('pin'), isFalse);
    });

    test(
      'sync omits since on the full sync and sends the device object',
      () async {
        final device = CinemaDevice(id: 'd' * 32, name: 'Mac', kind: 'mac');
        final reply = await api.sync(token: _token, device: device);
        expect(reply['revision'], 3);
        expect(calls.last, {
          'op': 'cinema',
          'request': {
            'action': 'sync',
            'token': _token,
            'device': {'id': 'd' * 32, 'name': 'Mac', 'kind': 'mac'},
          },
        });
        expect(_requestOf(calls.last).containsKey('since'), isFalse);

        await api.sync(token: _token, device: device, since: 7);
        expect(_requestOf(calls.last)['since'], 7);
      },
    );

    test('update_progress maps token, device_id and entries', () async {
      final entry = cinemaProgressEntry(
        key: 'k',
        time: 98,
        duration: 100,
        completed: true,
        title: '三体',
        path: _mediaPath,
      );
      final reply = await api.updateProgress(
        token: _token,
        deviceId: 'd' * 32,
        entries: [entry],
      );
      expect(reply['revision'], 4);
      expect(calls.last, {
        'op': 'cinema',
        'request': {
          'action': 'update_progress',
          'token': _token,
          'device_id': 'd' * 32,
          'entries': [entry],
        },
      });
      final request = _requestOf(calls.last);
      expect(
        (request['entries'] as List).single,
        containsPair('completed', true),
      );
    });

    test('malformed auth replies raise a readable format error', () async {
      final broken = CinemaApi(
        (_) async => {'profile': _profileJson, 'token': ''},
      );
      await expectLater(
        broken.unlockProfile('p1'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('不完整的档案信息'),
          ),
        ),
      );
      final missing = CinemaApi((_) async => {'token': _token});
      await expectLater(
        missing.createProfile('x'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('CinemaStore', () {
    test(
      'credential key is the canonical origin sha256 and round-trips',
      () async {
        const store = CinemaStore();
        final digest = sha256
            .convert(utf8.encode('https://example.com/ops'))
            .toString();
        expect(
          CinemaStore.credentialKey('HTTPS://Example.COM/ops///?x=1#f'),
          'xingxun.cinema.v1.$digest',
        );
        expect(
          CinemaStore.credentialKey('https://example.com/ops/'),
          CinemaStore.credentialKey('https://example.com/ops'),
        );

        const credential = CinemaCredential(
          profileId: 'p1',
          profileName: '客厅',
          token: _token,
        );
        await store.saveCredential('https://example.com/ops/', credential);
        final loaded = await store.loadCredential('https://example.com/ops');
        expect(loaded, isNotNull);
        expect(loaded!.profileId, 'p1');
        expect(loaded.profileName, '客厅');
        expect(loaded.token, _token);

        // Another server origin never sees this credential.
        expect(await store.loadCredential('https://example.com/other'), isNull);

        await store.clearCredential('https://example.com/ops');
        expect(await store.loadCredential('https://example.com/ops'), isNull);
      },
    );

    test(
      'corrupt or incomplete stored JSON is treated as no credential',
      () async {
        final key = CinemaStore.credentialKey(_origin);
        FlutterSecureStorage.setMockInitialValues({key: 'not json'});
        expect(await const CinemaStore().loadCredential(_origin), isNull);

        FlutterSecureStorage.setMockInitialValues({
          key: jsonEncode({
            'profileId': 'p1',
            'profileName': '客厅',
            'token': '',
          }),
        });
        expect(await const CinemaStore().loadCredential(_origin), isNull);
      },
    );

    test(
      'device id is generated once as 32 hex and kept in SharedPreferences',
      () async {
        final first = await loadCinemaDeviceId();
        expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(first), isTrue);
        expect(await loadCinemaDeviceId(), first);
        final preferences = await SharedPreferences.getInstance();
        expect(preferences.getString('cinema.device.id'), first);

        final second = await loadCinemaDeviceId();
        expect(second, first);
        expect(cinemaDeviceName(), isNotEmpty);
      },
    );
  });

  group('CinemaPlayback.start', () {
    test(
      'without a credential playback keeps the original no-sync behaviour',
      () async {
        final api = _CinemaTestApi(origin: _origin);
        final start = await CinemaPlayback.start(api, _mediaPath);
        expect(start.active, isFalse);
        expect(start.sessionId, isNull);
        expect(start.startSeconds, 0);
        expect(api.calls, isEmpty);
      },
    );

    test('old servers and network failures return a no-sync result', () async {
      await _seedCredential();
      final api = _CinemaTestApi(
        origin: _origin,
        onCall: (_) async => throw StateError('请求格式无效'),
      );
      final start = await CinemaPlayback.start(api, _mediaPath);
      expect(start.active, isFalse);
      expect(start.startSeconds, 0);
      // It did try the cinema sync (so settings can tell the user to upgrade).
      expect(api.calls, hasLength(1));
      final request = _requestOf(api.calls.single);
      expect(request['action'], 'sync');
      expect(request['token'], _token);
      expect(request['device'], {
        'id': await loadCinemaDeviceId(),
        'name': cinemaDeviceName(),
        'kind': 'mac',
      });
      expect(request.containsKey('since'), isFalse);

      final offline = _CinemaTestApi(
        origin: _origin,
        onCall: (_) async => throw const SocketException('offline'),
      );
      final failed = await CinemaPlayback.start(offline, _mediaPath);
      expect(failed.active, isFalse);
      expect(failed.startSeconds, 0);
    });

    test('start resumes the matching non-removed progress row', () async {
      await _seedCredential();
      final key = cinemaContentKey(_origin, _mediaPath);
      late Map<String, Object?> syncRequest;
      final api = _CinemaTestApi(
        origin: _origin,
        onCall: (operation) async {
          final request = _requestOf(operation);
          if (request['action'] == 'sync') syncRequest = request;
          return _syncReply(
            progress: [
              _progressRow(
                key: 'path:other:0000000000000000',
                time: 50,
                duration: 100,
              ),
              _progressRow(key: key, time: 321.5, duration: 7200),
              _progressRow(key: key, time: 88, duration: 7200, removed: true),
            ],
          );
        },
      );
      final start = await CinemaPlayback.start(api, _mediaPath);
      expect(start.active, isTrue);
      // The removed row for the same key came last and wins.
      expect(start.startSeconds, 0);
      expect(start.title, '三体 (2023)');
      expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(start.sessionId!), isTrue);

      expect(syncRequest['action'], 'sync');
      expect(syncRequest['token'], _token);
      expect(syncRequest['device'], {
        'id': await loadCinemaDeviceId(),
        'name': cinemaDeviceName(),
        'kind': 'mac',
      });
      expect(syncRequest.containsKey('since'), isFalse);
      expect(api.calls, hasLength(1));
      await CinemaPlayback.finish(start.sessionId);
    });

    test(
      'start clamps a saved position and ignores completed / removed rows',
      () async {
        await _seedCredential();
        final key = cinemaContentKey(_origin, _mediaPath);
        Future<CinemaPlaybackStart> startWith(List<Map<String, Object?>> rows) {
          CinemaPlayback.debugReset();
          final api = _CinemaTestApi(
            origin: _origin,
            onCall: (_) async => _syncReply(progress: rows),
          );
          return CinemaPlayback.start(api, _mediaPath);
        }

        var start = await startWith([
          _progressRow(key: key, time: 321.5, duration: 7200),
        ]);
        expect(start.startSeconds, 321.5);
        await CinemaPlayback.finish(start.sessionId);

        start = await startWith([
          _progressRow(key: key, time: 7190, duration: 7200),
        ]);
        expect(start.startSeconds, 0, reason: 'completed rows must not resume');
        await CinemaPlayback.finish(start.sessionId);

        start = await startWith([
          _progressRow(key: key, time: 99999, duration: 7200),
        ]);
        expect(start.startSeconds, 0, reason: 'beyond the completed threshold');
        await CinemaPlayback.finish(start.sessionId);

        start = await startWith([
          _progressRow(key: key, time: 42, duration: 7200, completed: true),
        ]);
        expect(start.startSeconds, 0);
        await CinemaPlayback.finish(start.sessionId);
      },
    );
  });

  group('CinemaPlayback progress reporting', () {
    test(
      'updates are serialized per session and carry the session payload',
      () async {
        await _seedCredential();
        final key = cinemaContentKey(_origin, _mediaPath);
        final updates = <Map<String, Object?>>[];
        final firstReply = Completer<dynamic>();
        final api = _CinemaTestApi(
          origin: _origin,
          onCall: (operation) {
            final request = _requestOf(operation);
            if (request['action'] == 'sync') {
              return Future<dynamic>.value(_syncReply());
            }
            updates.add(request);
            if (updates.length == 1) return firstReply.future;
            return Future<dynamic>.value({
              'revision': 4,
              'progress': <dynamic>[],
              'lists': <dynamic>[],
            });
          },
        );
        final start = await CinemaPlayback.start(api, _mediaPath);
        final id = start.sessionId!;

        // Two events arrive while the first request is still in flight.
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 30.0,
          'duration': 100.0,
          'completed': false,
          'playing': true,
        });
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 35.0,
          'duration': 100.0,
          'completed': false,
          'playing': true,
        });
        await _pump();
        expect(
          updates,
          hasLength(1),
          reason: 'second update waits for the first',
        );

        firstReply.complete({
          'revision': 4,
          'progress': <dynamic>[],
          'lists': <dynamic>[],
        });
        await _pump();
        expect(updates, hasLength(2));

        final first = updates[0];
        expect(first.keys.toSet(), {'action', 'token', 'device_id', 'entries'});
        expect(first['action'], 'update_progress');
        expect(first['token'], _token);
        expect(first['device_id'], await loadCinemaDeviceId());
        expect(first['device_id'], matches(RegExp(r'^[0-9a-f]{32}$')));
        final firstEntry = (first['entries'] as List).single as Map;
        expect(firstEntry, containsPair('key', key));
        expect(firstEntry, containsPair('time', 30.0));
        expect(firstEntry, containsPair('duration', 100.0));
        expect(firstEntry, containsPair('completed', false));
        expect(firstEntry, containsPair('remove', false));
        expect(firstEntry, containsPair('title', '三体 (2023)'));
        expect(firstEntry, containsPair('path', _mediaPath));
        expect(firstEntry.containsKey('server_id'), isFalse);

        // The queued event is sent afterwards with the newer position.
        final secondEntry = (updates[1]['entries'] as List).single as Map;
        expect(secondEntry['time'], 35.0);
        expect(secondEntry['completed'], false);

        // Closing report: final position is sent, then the session is dropped.
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 40.0,
          'duration': 100.0,
          'completed': false,
          'playing': false,
          'closed': true,
        });
        await _pump();
        expect(updates, hasLength(3));
        final finalEntry = (updates[2]['entries'] as List).single as Map;
        expect(finalEntry['time'], 40.0);
        expect(finalEntry['completed'], false);

        await CinemaPlayback.finish(id);
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 50.0,
          'duration': 100.0,
          'completed': false,
          'playing': true,
        });
        await _pump();
        expect(
          updates,
          hasLength(3),
          reason: 'a closed session ignores late reports',
        );
      },
    );

    test(
      'completion is sent once via the threshold or the native flag',
      () async {
        await _seedCredential();
        final updates = <Map<String, Object?>>[];
        final api = _CinemaTestApi(
          origin: _origin,
          onCall: (operation) async {
            final request = _requestOf(operation);
            if (request['action'] == 'sync') return _syncReply();
            updates.add(request);
            return {
              'revision': 4,
              'progress': <dynamic>[],
              'lists': <dynamic>[],
            };
          },
        );
        final start = await CinemaPlayback.start(api, _mediaPath);
        final id = start.sessionId!;

        // Native did not flag completion, but 98.2 s of 100 s is past the threshold.
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 98.2,
          'duration': 100.0,
          'completed': false,
          'playing': false,
        });
        await _pump();
        var entry = (updates.last['entries'] as List).single as Map;
        expect(entry['completed'], isTrue);
        expect(entry['remove'], isFalse);
        expect(updates, hasLength(1));

        // Repeated end-of-play reports do not keep writing "watched".
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 99.0,
          'duration': 100.0,
          'completed': true,
          'playing': false,
        });
        await _pump();
        expect(updates, hasLength(1));

        // Seeking back to the middle re-opens the in-progress row.
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 20.0,
          'duration': 100.0,
          'completed': false,
          'playing': true,
        });
        await _pump();
        entry = (updates.last['entries'] as List).single as Map;
        expect(entry['time'], 20.0);
        expect(entry['completed'], isFalse);
        expect(updates, hasLength(2));

        // Native completion wins even before the threshold (e.g. short clips).
        CinemaPlayback.handleNativeProgress({
          'sessionId': id,
          'time': 10.0,
          'duration': 100.0,
          'completed': true,
          'playing': false,
        });
        await _pump();
        entry = (updates.last['entries'] as List).single as Map;
        expect(entry['completed'], isTrue);
        expect(updates, hasLength(3));
        await CinemaPlayback.finish(id);
      },
    );

    test('a position under 3 seconds clears the stored progress', () async {
      await _seedCredential();
      final updates = <Map<String, Object?>>[];
      final api = _CinemaTestApi(
        origin: _origin,
        onCall: (operation) async {
          final request = _requestOf(operation);
          if (request['action'] == 'sync') return _syncReply();
          updates.add(request);
          return {'revision': 4, 'progress': <dynamic>[], 'lists': <dynamic>[]};
        },
      );
      final start = await CinemaPlayback.start(api, _mediaPath);
      CinemaPlayback.handleNativeProgress({
        'sessionId': start.sessionId,
        'time': 1.5,
        'duration': 100.0,
        'completed': false,
        'playing': true,
      });
      await _pump();
      final entry = (updates.single['entries'] as List).single as Map;
      expect(entry['time'], 1.5);
      expect(entry['completed'], isFalse);
      expect(entry['remove'], isTrue);
      await CinemaPlayback.finish(start.sessionId);
    });

    test(
      'unknown sessions and bad payloads are ignored without throwing',
      () async {
        final api = _CinemaTestApi(origin: _origin);
        CinemaPlayback.handleNativeProgress({
          'sessionId': 'f' * 32,
          'time': 12.0,
          'duration': 100.0,
          'completed': false,
          'playing': true,
        });
        await _seedCredential();
        final started = await CinemaPlayback.start(
          _CinemaTestApi(origin: _origin, onCall: (_) async => _syncReply()),
          _mediaPath,
        );
        CinemaPlayback.handleNativeProgress({
          'sessionId': started.sessionId,
          'time': 'oops',
          'duration': 0,
          'completed': false,
          'playing': true,
        });
        CinemaPlayback.handleNativeProgress({'sessionId': started.sessionId});
        await _pump();
        expect(api.calls, isEmpty);
        await CinemaPlayback.finish(started.sessionId);
      },
    );

    test('concurrent sessions each serialize independently', () async {
      await _seedCredential();
      final updates = <String>[];
      final api = _CinemaTestApi(
        origin: _origin,
        onCall: (operation) async {
          final request = _requestOf(operation);
          if (request['action'] == 'sync') {
            return _syncReply(
              progress: [
                _progressRow(
                  key: cinemaContentKey(_origin, 'Movies/b.mkv'),
                  time: 12,
                  duration: 200,
                  title: 'b',
                  path: 'Movies/b.mkv',
                ),
              ],
            );
          }
          final entry = (request['entries'] as List).single as Map;
          updates.add('${entry['path']}@${entry['time']}');
          return {'revision': 5, 'progress': <dynamic>[], 'lists': <dynamic>[]};
        },
      );
      final a = await CinemaPlayback.start(api, 'Movies/a.mkv');
      final b = await CinemaPlayback.start(api, 'Movies/b.mkv');
      expect(a.startSeconds, 0);
      expect(b.startSeconds, 12);
      CinemaPlayback.handleNativeProgress({
        'sessionId': a.sessionId,
        'time': 30.0,
        'duration': 100.0,
        'completed': false,
        'playing': true,
      });
      CinemaPlayback.handleNativeProgress({
        'sessionId': b.sessionId,
        'time': 40.0,
        'duration': 200.0,
        'completed': false,
        'playing': true,
      });
      await _pump();
      expect(updates.toSet(), {'Movies/a.mkv@30.0', 'Movies/b.mkv@40.0'});
      await CinemaPlayback.finish(a.sessionId);
      await CinemaPlayback.finish(b.sessionId);
    });

    testWidgets('native calls on xingxun/cinema reach the registered session', (
      tester,
    ) async {
      await _seedCredential();
      final updates = <Map<String, Object?>>[];
      final api = _CinemaTestApi(
        origin: _origin,
        onCall: (operation) async {
          final request = _requestOf(operation);
          if (request['action'] == 'sync') return _syncReply();
          updates.add(request);
          return {'revision': 4, 'progress': <dynamic>[], 'lists': <dynamic>[]};
        },
      );
      final start = await CinemaPlayback.start(api, _mediaPath);
      installCinemaSyncChannel();
      installCinemaSyncChannel(); // idempotent: no duplicate handler

      const codec = StandardMethodCodec();
      final message = codec.encodeMethodCall(
        MethodCall('playback', <String, Object?>{
          'sessionId': start.sessionId,
          'time': 62.5,
          'duration': 100.0,
          'completed': false,
          'playing': true,
        }),
      );
      final handled = Completer<ByteData?>();
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'xingxun/cinema',
        message,
        handled.complete,
      );
      await tester.pump();
      await tester.pump();
      expect(handled.isCompleted, isTrue);
      expect(updates, hasLength(1));
      expect(updates.single['action'], 'update_progress');
      expect(updates.single['token'], _token);
      final entry = (updates.single['entries'] as List).single as Map;
      expect(entry['key'], cinemaContentKey(_origin, _mediaPath));
      expect(entry['time'], 62.5);
      expect(entry['completed'], isFalse);
      expect(entry['remove'], isFalse);

      // Calls for anything else (or unknown sessions) are acknowledged no-ops.
      final ignored = Completer<ByteData?>();
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'xingxun/cinema',
        codec.encodeMethodCall(
          const MethodCall('playback', <String, Object?>{
            'sessionId': 'ffffffffffffffffffffffffffffffff',
            'time': 1.0,
            'duration': 100.0,
          }),
        ),
        ignored.complete,
      );
      await tester.pump();
      expect(ignored.isCompleted, isTrue);
      expect(updates, hasLength(1));

      await CinemaPlayback.finish(start.sessionId);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('影院协同 settings page', () {
    const server = ServerProfile(
      id: 'local',
      name: '测试服务器',
      origin: 'https://example.invalid/ops',
      rememberSecret: true,
    );

    testWidgets('lists profiles, unlocks with PIN, saves and disconnects', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'xingxun.desktop.servers.v1': jsonEncode([server.toJson()]),
      });
      FlutterSecureStorage.setMockInitialValues({'server-key-local': 'test'});
      final api = _CinemaUiApi(origin: server.origin, serverId: server.id);

      await tester.pumpWidget(XingxunDesktopApp(createApi: (_, _) => api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('desktop-servers')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('点击连接管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('桌面与外观'));
      await tester.pumpAndSettle();
      final page = find.byKey(const ValueKey('settings-cinema'));
      await tester.ensureVisible(page);
      await tester.tap(page);
      await tester.pumpAndSettle();

      expect(find.text('影院协同'), findsWidgets);
      expect(find.byKey(const ValueKey('cinema-profiles')), findsOneWidget);
      expect(find.text('客厅'), findsOneWidget);
      expect(find.text('书房'), findsOneWidget);
      // The first profile has a PIN, so the unlock form asks for it.
      expect(find.byKey(const ValueKey('cinema-pin')), findsOneWidget);

      // Wrong PIN (too short) is rejected locally without a request.
      final listCalls = api.cinemaCalls.length;
      await tester.enterText(find.byKey(const ValueKey('cinema-pin')), '12');
      await tester.tap(find.byKey(const ValueKey('cinema-unlock')));
      await tester.pumpAndSettle();
      expect(find.text('请输入 4–8 位数字 PIN'), findsOneWidget);
      expect(api.cinemaCalls.length, listCalls);

      await tester.enterText(find.byKey(const ValueKey('cinema-pin')), '1234');
      await tester.tap(find.byKey(const ValueKey('cinema-unlock')));
      await tester.pumpAndSettle();
      expect(api.cinemaCalls.last, {
        'action': 'unlock_profile',
        'id': 'p1',
        'pin': '1234',
      });
      expect(find.byKey(const ValueKey('cinema-current')), findsOneWidget);
      final stored = await const CinemaStore().loadCredential(server.origin);
      expect(stored?.profileId, 'p1');
      expect(stored?.token, _token);

      await tester.ensureVisible(
        find.byKey(const ValueKey('cinema-disconnect')),
      );
      await tester.tap(find.byKey(const ValueKey('cinema-disconnect')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('cinema-current')), findsNothing);
      expect(await const CinemaStore().loadCredential(server.origin), isNull);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('creates a profile through the form', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'xingxun.desktop.servers.v1': jsonEncode([server.toJson()]),
      });
      FlutterSecureStorage.setMockInitialValues({'server-key-local': 'test'});
      final api = _CinemaUiApi(origin: server.origin, serverId: server.id);

      await tester.pumpWidget(XingxunDesktopApp(createApi: (_, _) => api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('desktop-servers')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('点击连接管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('桌面与外观'));
      await tester.pumpAndSettle();
      final page = find.byKey(const ValueKey('settings-cinema'));
      await tester.ensureVisible(page);
      await tester.tap(page);
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey('cinema-new-toggle')),
      );
      await tester.tap(find.byKey(const ValueKey('cinema-new-toggle')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('cinema-name')), '书房');
      await tester.enterText(
        find.byKey(const ValueKey('cinema-new-pin')),
        '4321',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('cinema-create')));
      await tester.tap(find.byKey(const ValueKey('cinema-create')));
      await tester.pumpAndSettle();

      expect(api.cinemaCalls.last, {
        'action': 'create_profile',
        'name': '书房',
        'pin': '4321',
      });
      expect(find.byKey(const ValueKey('cinema-current')), findsOneWidget);
      final stored = await const CinemaStore().loadCredential(server.origin);
      expect(stored?.profileId, 'p_created');
      expect(stored?.profileName, '书房');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('old servers show the upgrade guidance', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'xingxun.desktop.servers.v1': jsonEncode([server.toJson()]),
      });
      FlutterSecureStorage.setMockInitialValues({'server-key-local': 'test'});
      final api = _CinemaUiApi(
        origin: server.origin,
        serverId: server.id,
        unsupported: true,
      );

      await tester.pumpWidget(XingxunDesktopApp(createApi: (_, _) => api));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('desktop-servers')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('点击连接管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('桌面与外观'));
      await tester.pumpAndSettle();
      final page = find.byKey(const ValueKey('settings-cinema'));
      await tester.ensureVisible(page);
      await tester.tap(page);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('cinema-upgrade')), findsOneWidget);
      expect(find.text('请升级服务端'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('asks to connect a server before cinema sync can be used', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({'ui.desktop': false});
      await tester.pumpWidget(const XingxunDesktopApp());
      await tester.pumpAndSettle();
      await tester.tap(find.text('系统设置'));
      await tester.pumpAndSettle();
      final page = find.byKey(const ValueKey('settings-cinema'));
      await tester.ensureVisible(page);
      await tester.tap(page);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('cinema-connect-required')),
        findsOneWidget,
      );
      expect(find.text('请先连接服务器，再使用影院协同。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  });
}

/// 设置页测试用的假服务端：实现 list/unlock/create 与连接检查。
class _CinemaUiApi extends Fake implements ServerApi {
  _CinemaUiApi({
    required this.origin,
    required this.serverId,
    this.unsupported = false,
  }) : profile = ServerProfile(id: serverId, name: '测试服务器', origin: origin);

  final String origin, serverId;
  final bool unsupported;
  final cinemaCalls = <Map<String, Object?>>[];

  @override
  final ServerProfile profile;

  @override
  Future<bool> checkHealth() async => true;

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    if (op['op'] == 'cinema') {
      if (unsupported) throw StateError('请求格式无效');
      final request = Map<String, Object?>.from(op['request'] as Map);
      cinemaCalls.add(request);
      switch (request['action']) {
        case 'list_profiles':
          return {
            'profiles': [
              {..._profileJson},
              {
                ..._profileJson,
                'id': 'p2',
                'name': '书房',
                'color': '#4CA6F2',
                'has_pin': false,
              },
            ],
          };
        case 'unlock_profile':
          expect(request['id'], 'p1');
          return {
            'profile': {..._profileJson},
            'token': _token,
            'revision': 1,
          };
        case 'create_profile':
          return {
            'profile': {
              ..._profileJson,
              'id': 'p_created',
              'name': request['name'],
              'has_pin': request['pin'] != null,
            },
            'token': _token,
            'revision': 1,
          };
        case 'sync':
          return _syncReply();
        default:
          return <String, dynamic>{};
      }
    }
    return switch (op['op']) {
      'serverstatus' => {'serverVersion': '1.0'},
      'home' || 'page' => {'entries': <dynamic>[]},
      _ => <String, dynamic>{},
    };
  }

  @override
  void close() {}
}
