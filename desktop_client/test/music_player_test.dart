import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart' show MusicPanel;
import 'package:xingxun_desktop/media_stream.dart';
import 'package:xingxun_desktop/music_player.dart';

class _Audio extends Fake implements AudioPlayer {
  final events = StreamController<AudioEvent>.broadcast();
  final positions = StreamController<Duration>.broadcast();
  Completer<void>? preparation;
  bool running = false, disposed = false;

  @override
  Source? source;
  @override
  double volume = 1;
  @override
  Stream<AudioEvent> get eventStream => events.stream;
  @override
  Stream<Duration> get onPositionChanged => positions.stream;

  @override
  Future<void> setSource(Source source) async {
    this.source = source;
    await preparation?.future;
    events.add(
      const AudioEvent(
        eventType: AudioEventType.duration,
        duration: Duration(minutes: 1),
      ),
    );
  }

  @override
  Future<void> resume() async => running = true;
  @override
  Future<void> pause() async => running = false;
  @override
  Future<void> seek(Duration position) async => positions.add(position);
  @override
  Future<void> setVolume(double volume) async => this.volume = volume;

  Future<void> finish() async {
    events.add(const AudioEvent(eventType: AudioEventType.complete));
    await pumpEventQueue();
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    running = false;
    await events.close();
    await positions.close();
  }
}

class _Proxy extends Fake implements MediaStreamServer {
  @override
  final url = Uri.parse('http://127.0.0.1:12345/random.mp3');
  bool closed = false;

  @override
  Future<void> close() async => closed = true;
}

void main() {
  const asset = MusicTrack(
    path: 'music/nightfall.mp3',
    source: MusicSource.asset,
  );
  const local = MusicTrack(path: r'C:\音乐\A.B.MP3', source: MusicSource.local);
  const remote = MusicTrack(path: 'server/a.mp3', source: MusicSource.remote);
  final devices = <_Audio>[];
  final proxies = <_Proxy>[];
  late MusicPlayer player;

  setUp(() {
    devices.clear();
    proxies.clear();
    player = MusicPlayer(
      createPlayer: () => (devices..add(_Audio())).last,
      openRemote: (track) async => (proxies..add(_Proxy())).last,
    );
    addTearDown(player.dispose);
  });

  testWidgets('按空格播放，拖动进度，静音和切歌会影响当前音频', (tester) async {
    player.add([
      asset,
      const MusicTrack(path: 'music/daybreak.mp3', source: MusicSource.asset),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: MusicPanel(player: player)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(devices.single.running, isTrue);
    await tester.tap(find.byTooltip('暂停播放'));
    await tester.pumpAndSettle();
    expect(devices.single.running, isFalse);
    await tester.tap(find.byType(Slider).first);
    await tester.pumpAndSettle();
    expect(player.position.inSeconds, closeTo(30, 1));
    await tester.tap(find.byTooltip('静音'));
    await tester.pumpAndSettle();
    expect(devices.single.volume, 0);
    await tester.tap(find.byTooltip('下一首'));
    await tester.pumpAndSettle();
    expect(player.index, 1);
    expect(devices.first.disposed, isTrue);
    expect(devices.last.running, isTrue);
    expect(devices.last.volume, 0);
    await tester.tap(find.byTooltip('取消静音'));
    await tester.pumpAndSettle();
    expect(devices.last.volume, greaterThan(0));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(player.current, asset);
    await tester.pumpWidget(const SizedBox());
  });

  test('导入按来源和路径去重，保留顺序，尚未播放时不打开音频', () async {
    expect(player.current, isNull);
    await player.next();
    player.add([asset, local, remote, asset]);
    player.add([
      MusicTrack(path: remote.path, source: remote.source),
      MusicTrack(path: remote.path, source: MusicSource.local),
    ]);
    expect(player.tracks, hasLength(4));
    expect(player.current, asset);
    expect(local.name, 'A.B.MP3');
    expect(local.title, 'A.B');
    expect(local.extension, 'mp3');
    expect(devices, isEmpty);
    expect(proxies, isEmpty);
    player.add([local], play: true);
    await pumpEventQueue();
    expect(player.current, local);
    expect((devices.single.source as DeviceFileSource).path, local.path);
    expect(player.playing, isTrue);
  });

  test('播放、暂停、继续、拖动和音量调整复用同一音频实例', () async {
    player.add([asset, local]);
    await player.toggle();
    final audio = devices.single;
    expect((audio.source as AssetSource).path, asset.path);
    expect(audio.running, isTrue);
    expect(player.duration, const Duration(minutes: 1));
    await player.toggle();
    expect(audio.running, isFalse);
    await player.seek(const Duration(seconds: 23));
    expect(player.position, const Duration(seconds: 23));
    await player.seek(const Duration(minutes: 3));
    expect(player.position, player.duration);
    await player.setVolume(2);
    expect(audio.volume, 1);
    await player.setVolume(0.4);
    await player.toggle();
    expect(audio.running, isTrue);
    await player.next();
    expect(audio.disposed, isTrue);
    expect(devices.last.volume, 0.4);
    expect(player.position, Duration.zero);
  });

  test('播放位置只通知进度监听器，切换曲目时进度归零', () async {
    player.add([asset, local]);
    await player.toggle();
    final ticks = <Duration>[];
    var changes = 0;
    player.addListener(() => changes++);
    player.progress.addListener(() => ticks.add(player.progress.value));
    const tick = Duration(milliseconds: 200);
    devices.single.positions
      ..add(tick)
      ..add(tick)
      ..add(tick * 2);
    await pumpEventQueue();
    expect(ticks, [tick, tick * 2]);
    expect(player.position, tick * 2);
    expect(changes, 0);
    await player.next();
    expect(ticks.last, Duration.zero);
    expect(changes, greaterThan(0));
  });

  test('自然结束遵循顺序、列表循环、单曲循环，手动切歌不受单曲循环限制', () async {
    player.add([asset, local]);
    await player.toggle();
    await devices.last.finish();
    expect(player.current, local);
    await devices.last.finish();
    expect(player.playing, isFalse);
    expect(player.current, local);
    player.cycleRepeat();
    await player.toggle();
    await devices.last.finish();
    expect(player.current, asset);
    player.cycleRepeat();
    await devices.last.finish();
    expect(player.current, asset);
    expect(player.playing, isTrue);
    await player.previous();
    expect(player.current, local);
    player.cycleRepeat();
    expect(player.repeat, MusicRepeat.off);
  });

  test('随机播放每首一次，上一首可回到刚才的曲目', () async {
    player.toggleShuffle();
    player.add([asset, local, remote]);
    await player.toggle();
    await devices.last.finish();
    final second = player.current;
    await devices.last.finish();
    expect({asset, second, player.current}, hasLength(3));
    await player.previous();
    expect(player.current, second);
    player.toggleShuffle();
    expect(player.tracks, [asset, local, remote]);
  });

  test('移除前面的曲目不打断播放，移除当前曲目时接着播放，清空时释放代理', () async {
    player.add([asset, local, remote]);
    await player.playAt(1);
    player.remove(0);
    expect(player.index, 0);
    expect(player.current, local);
    expect(devices.single.running, isTrue);
    player.remove(0);
    await pumpEventQueue();
    expect(player.current, remote);
    expect(
      (devices.last.source as UrlSource).url,
      proxies.single.url.toString(),
    );
    player.clear();
    expect(player.current, isNull);
    expect(devices.last.disposed, isTrue);
    expect(proxies.single.closed, isTrue);
    expect(player.playing, isFalse);
  });

  test('快速切换或退出后，迟到的远程请求只能关闭自己的代理', () async {
    player.add([remote, local]);
    final first = player.playAt(0);
    expect(player.loading, isTrue);
    await player.next();
    await first;
    expect(proxies.single.closed, isTrue);
    expect(player.current, local);
    expect(devices.single.running, isTrue);
    final pending = player.playAt(0);
    player.clear();
    await pending;
    expect(proxies.last.closed, isTrue);
    expect(devices.single.disposed, isTrue);
  });

  test('过期的解码结果不会覆盖新的播放状态', () async {
    player.add([asset, local]);
    final pending = player.playAt(0);
    final stale = devices.single..preparation = Completer<void>();
    await pumpEventQueue();
    expect(stale.source, isA<AssetSource>());
    await player.next();
    stale.preparation!.complete();
    await pending;
    expect(stale.disposed, isTrue);
    expect(stale.running, isFalse);
    expect(player.current, local);
    expect(player.playing, isTrue);
  });

  test('加载中取消后立即重播，过期实例的失败不会中断新实例', () async {
    player.add([asset]);
    final pending = player.toggle();
    final stale = devices.single..preparation = Completer<void>();
    await pumpEventQueue();
    await player.toggle();
    expect(player.loading, isFalse);
    await player.toggle();
    stale.preparation!.completeError(StateError('cancelled'));
    await pending;
    expect(stale.disposed, isTrue);
    expect(player.failed, isFalse);
    await Future.wait([player.toggle(), player.toggle()]);
    expect(player.playing, isTrue);
    expect(devices.last.running, isTrue);
  });

  test('退出后迟到的远程代理直接关闭，不再创建播放器', () async {
    final proxy = _Proxy();
    final session = MusicPlayer(
      openRemote: (_) async => proxy,
      createPlayer: () => (devices..add(_Audio())).last,
    )..add([remote]);
    final pending = session.playAt(0);
    session.dispose();
    await pending;
    expect(proxy.closed, isTrue);
    expect(devices, isEmpty);
  });

  test('异步错误停止播放并释放代理，重试重新获取代理，换曲后关闭', () async {
    player.add([remote, local]);
    await player.toggle();
    devices.single.events.addError(StateError('network error'));
    await pumpEventQueue();
    expect(player.failed, isTrue);
    expect(player.playing, isFalse);
    expect(proxies.single.closed, isTrue);
    await player.toggle();
    expect(player.failed, isFalse);
    expect(player.playing, isTrue);
    expect(proxies, hasLength(2));
    await player.next();
    expect(proxies.last.closed, isTrue);
  });
}
