part of 'main.dart';

/// 只取消本次图片或目录读取，不关闭终端和普通传输共用的 HttpClient。
/// 同一次读取可能包含认证、目录分页、探测和多次分块下载。
class _ImageRequest {
  _ImageRequest({this.timeoutMessage = '图片读取超时'});

  final String timeoutMessage;
  static final _key = Object();
  static _ImageRequest? get _current => Zone.current[_key] as _ImageRequest?;

  final _stopped = Completer<Never>();
  Timer? _timer;
  VoidCallback? _abort;
  StateError? _error;

  Future<T> run<T>(Future<T> Function() read) async {
    _progress();
    try {
      return await Future.any<T>([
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
    _timer = Timer(const Duration(seconds: 20), () => cancel(timeoutMessage));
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
