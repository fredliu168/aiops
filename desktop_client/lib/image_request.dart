part of 'main.dart';

/// 只取消这一张图片的请求，不关闭终端和普通传输共用的 HttpClient。
/// 同一次读取可能包含认证、探测和多次分块下载。
class _ImageRequest {
  static final _key = Object();
  static _ImageRequest? get _current => Zone.current[_key] as _ImageRequest?;

  final _stopped = Completer<Uint8List>();
  Timer? _timer;
  VoidCallback? _abort;
  StateError? _error;

  Future<Uint8List> run(Future<Uint8List> Function() read) async {
    _progress();
    try {
      return await Future.any([
        _stopped.future,
        runZoned(() => Future.sync(read), zoneValues: {_key: this}),
      ]);
    } finally {
      _timer?.cancel();
      _abort = null;
    }
  }

  void _progress() {
    if (_error != null) throw _error!;
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 20), () => cancel('图片读取超时'));
  }

  void cancel([String message = '已取消']) {
    if (_error != null) return;
    _timer?.cancel();
    _error = StateError(message);
    _stopped.completeError(_error!);
    _abort?.call();
  }

  static Future<HttpClientRequest> post(HttpClient client, Uri uri) async {
    final task = _current;
    task?._progress();
    final request = await client.postUrl(uri);
    if (task != null) {
      if (task._error != null) {
        request.abort();
        throw task._error!;
      }
      task._abort = request.abort;
    }
    return request;
  }

  static Stream<List<int>> body(HttpClientResponse response) {
    final task = _current;
    return task == null ? response : task._readBody(response);
  }

  Stream<List<int>> _readBody(HttpClientResponse response) async* {
    final stream = StreamIterator(response);
    _abort = () => unawaited(stream.cancel());
    try {
      _progress();
      while (await stream.moveNext()) {
        _progress();
        yield stream.current;
      }
      if (_error != null) throw _error!;
    } finally {
      _abort = null;
      await stream.cancel();
    }
  }
}
