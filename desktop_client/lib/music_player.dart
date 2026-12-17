import 'dart:async';
import 'dart:collection';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

import 'media_stream.dart';

enum MusicSource { asset, local, remote }

enum MusicRepeat { off, all, one }

@immutable
class MusicTrack {
  const MusicTrack({required this.path, required this.source});

  final String path;
  final MusicSource source;

  String get name => path.split(RegExp(r'[/\\]')).last;
  String get extension {
    final file = name;
    final dot = file.lastIndexOf('.');
    return dot < 0 ? '' : file.substring(dot + 1).toLowerCase();
  }

  String get title {
    final file = name;
    final dot = file.lastIndexOf('.');
    return dot <= 0 ? file : file.substring(0, dot);
  }

  @override
  bool operator ==(Object other) =>
      other is MusicTrack && other.source == source && other.path == path;

  @override
  int get hashCode => Object.hash(source, path);
}

class MusicPlayer extends ChangeNotifier {
  MusicPlayer({this._openRemote, AudioPlayer Function()? createPlayer})
    : _createPlayer = createPlayer ?? _newPlayer;

  final Future<MediaStreamServer> Function(MusicTrack)? _openRemote;
  final AudioPlayer Function() _createPlayer;

  static AudioPlayer _newPlayer() {
    // The plugin's error logger includes the source path or loopback URL.
    AudioLogger.logLevel = AudioLogLevel.none;
    final player = AudioPlayer();
    player.positionUpdater = TimerPositionUpdater(
      getPosition: player.getCurrentPosition,
      interval: const Duration(milliseconds: 200),
    );
    return player;
  }

  final _tracks = <MusicTrack>[];
  late final List<MusicTrack> tracks = UnmodifiableListView(_tracks);
  int _index = -1;
  int get index => _index;
  MusicTrack? get current => _index < 0 ? null : _tracks[_index];
  List<MusicTrack>? _shuffled;
  bool get shuffle => _shuffled != null;
  MusicRepeat _repeat = MusicRepeat.off;
  MusicRepeat get repeat => _repeat;
  bool _playing = false, _loading = false, _failed = false;
  bool get playing => _playing;
  bool get loading => _loading;
  bool get failed => _failed;
  // Only the timeline needs to rebuild on each native position update.
  final _progress = ValueNotifier(Duration.zero);
  ValueListenable<Duration> get progress => _progress;
  Duration get position => _progress.value;
  Duration _duration = Duration.zero;
  Duration get duration => _duration;
  double _volume = 0.8;
  double get volume => _volume;

  AudioPlayer? _player;
  MediaStreamServer? _proxy;
  StreamSubscription<AudioEvent>? _events;
  StreamSubscription<Duration>? _positions;
  int _generation = 0;

  void add(Iterable<MusicTrack> items, {bool play = false}) {
    final incoming = items.toSet();
    if (incoming.isEmpty) return;
    final first = incoming.first;
    incoming.removeAll(_tracks);
    _tracks.addAll(incoming);
    if (_index < 0) {
      _index = 0;
      if (shuffle) _shuffleFromCurrent();
    } else {
      _shuffled?.addAll(incoming.toList()..shuffle());
    }
    if (play) {
      unawaited(playAt(_tracks.indexOf(first)));
    } else {
      notifyListeners();
    }
  }

  void remove(int index) {
    if (index < 0 || index >= tracks.length) return;
    final removed = _tracks.removeAt(index);
    _shuffled?.remove(removed);
    if (index == _index) {
      _index = index >= tracks.length ? tracks.length - 1 : index;
      if (_index >= 0 && (playing || loading)) {
        unawaited(playAt(_index));
        return;
      }
      _reset();
    } else if (index < _index) {
      _index--;
    }
    notifyListeners();
  }

  void clear() {
    _reset();
    _index = -1;
    _tracks.clear();
    _shuffled?.clear();
    notifyListeners();
  }

  // A stable permutation makes Previous retrace Next without repeats.
  void _shuffleFromCurrent() {
    final rest = _tracks.toList()
      ..remove(current)
      ..shuffle();
    _shuffled = [?current, ...rest];
  }

  void toggleShuffle() {
    if (shuffle) {
      _shuffled = null;
    } else {
      _shuffleFromCurrent();
    }
    notifyListeners();
  }

  void cycleRepeat() {
    final modes = MusicRepeat.values;
    _repeat = modes[(_repeat.index + 1) % modes.length];
    notifyListeners();
  }

  Future<void> previous() => _step(-1);
  Future<void> next() => _step(1);

  Future<void> _step(int delta, {bool automatic = false}) async {
    if (current == null) return;
    final order = _shuffled ?? tracks;
    final target = order.indexOf(current!) + delta;
    if (automatic && repeat == MusicRepeat.one) {
      await playAt(index);
    } else if (automatic &&
        repeat == MusicRepeat.off &&
        target == order.length) {
      _reset();
      notifyListeners();
    } else {
      await playAt(tracks.indexOf(order[target % order.length]));
    }
  }

  Future<void> playAt(int index) async {
    if (index < 0 || index >= tracks.length) return;
    _reset();
    final generation = _generation;
    _index = index;
    final track = tracks[index];
    _loading = true;
    notifyListeners();
    if (generation != _generation) return;

    // A fresh player per source isolates native callbacks. In particular, a
    // delayed remote open or decoder must never start after a newer selection.
    AudioPlayer? preparing;
    try {
      if (track.source == MusicSource.remote) {
        final open = _openRemote;
        if (open == null) return _fail(generation);
        final proxy = await open(track);
        if (generation != _generation) {
          await proxy.close();
          return;
        }
        _proxy = proxy;
      }
      final source = switch (track.source) {
        MusicSource.asset => AssetSource(track.path),
        MusicSource.local => DeviceFileSource(track.path),
        MusicSource.remote => UrlSource(_proxy!.url.toString()),
      };
      final player = preparing = _createPlayer();
      _listen(player, generation);
      await player.setVolume(_volume);
      if (generation != _generation) return;
      await player.setSource(source).timeout(AudioPlayer.preparationTimeout);
      if (generation != _generation) return;
      preparing = null;
      _player = player;
      if (player.volume != _volume) await player.setVolume(_volume);
      if (generation != _generation) return;
      await player.resume();
      if (generation != _generation) return;
      _loading = false;
      _playing = true;
      notifyListeners();
    } catch (_) {
      _fail(generation);
    } finally {
      // Let setSource finish before disposing a pending native decoder.
      preparing?.dispose().ignore();
    }
  }

  void _listen(AudioPlayer player, int generation) {
    void onError(Object _) => _fail(generation);
    _events = player.eventStream.listen((event) {
      if (generation != _generation) return;
      if (event.eventType == AudioEventType.complete) {
        unawaited(_step(1, automatic: true));
      } else if (event.eventType == AudioEventType.duration &&
          (event.duration ?? Duration.zero) > Duration.zero) {
        _duration = event.duration!;
        notifyListeners();
      }
    }, onError: onError);
    _positions = player.onPositionChanged.listen((value) {
      if (generation != _generation || value.isNegative) return;
      _progress.value = value;
    }, onError: onError);
  }

  Future<void> toggle() async {
    if (loading) {
      _reset();
      notifyListeners();
    } else if (_player == null) {
      await playAt(index);
    } else {
      _playing = !_playing;
      notifyListeners();
      await _control((player) => playing ? player.resume() : player.pause());
    }
  }

  Future<void> seek(Duration position) async {
    if (loading || duration <= Duration.zero) return;
    final ms = position.inMilliseconds.clamp(0, duration.inMilliseconds);
    await _control((player) => player.seek(Duration(milliseconds: ms)));
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    notifyListeners();
    await _control((player) => player.setVolume(_volume));
  }

  Future<void> _control(Future<void> Function(AudioPlayer) command) async {
    final player = _player;
    if (player == null) return;
    final generation = _generation;
    try {
      await command(player);
    } catch (_) {
      _fail(generation);
    }
  }

  void _fail(int generation) {
    if (generation != _generation) return;
    _reset();
    _failed = true;
    notifyListeners();
  }

  void _reset({bool disposing = false}) {
    _generation++;
    unawaited(_events?.cancel());
    unawaited(_positions?.cancel());
    _events = null;
    _positions = null;
    _player?.dispose().ignore();
    _proxy?.close().ignore();
    _player = null;
    _proxy = null;
    _loading = _playing = _failed = false;
    _duration = Duration.zero;
    if (!disposing) _progress.value = Duration.zero;
  }

  @override
  void dispose() {
    _reset(disposing: true);
    _progress.dispose();
    super.dispose();
  }
}
