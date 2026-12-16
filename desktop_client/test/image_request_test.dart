import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

class _Headers extends Fake implements HttpHeaders {
  @override
  ContentType? contentType;
}

class _Response extends Stream<List<int>> implements HttpClientResponse {
  final body = StreamController<List<int>>();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => body.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Request extends Fake implements HttpClientRequest {
  final response = Completer<HttpClientResponse>();
  @override
  final headers = _Headers();
  bool aborted = false;

  @override
  Future<HttpClientResponse> close() => response.future;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    aborted = true;
    if (!response.isCompleted) {
      response.completeError(const HttpException('已取消'));
    }
  }
}

class _Client extends Fake implements HttpClient {
  @override
  Duration? connectionTimeout;
  @override
  set badCertificateCallback(
    bool Function(X509Certificate, String, int)? callback,
  ) {}

  final requests = <_Request>[];
  bool closed = false;
  @override
  Future<HttpClientRequest> postUrl(Uri url) async {
    final request = _Request();
    requests.add(request);
    return request;
  }

  @override
  void close({bool force = false}) => closed = true;
}

void main() {
  testWidgets('刷新和退出图库会中断目录连接，保留共用客户端', (tester) async {
    final client = _Client();
    final api = HttpOverrides.runZoned(
      () => ServerApi(
        const ServerProfile(
          id: 'slow',
          name: 'slow',
          origin: 'http://localhost',
        ),
        '00' * 32,
      ),
      createHttpClient: (_) => client,
    );
    addTearDown(api.close);
    await tester.pumpWidget(
      MaterialApp(
        home: ServerGalleryPanel(api: api, serverName: 'slow'),
      ),
    );
    await tester.pump();
    final first = client.requests.single;
    await tester.tap(find.byTooltip('刷新'));
    await tester.pump();
    expect(first.aborted, isTrue);
    expect(client.requests, hasLength(2));
    final response = _Response();
    client.requests.last.response.complete(response);
    await tester.pump();
    expect(response.body.hasListener, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(response.body.hasListener, isFalse);
    expect(client.closed, isFalse);
    unawaited(response.body.close());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('等待响应超时中止请求，重试后收到数据延长等待，关闭预览取消响应流', (tester) async {
    final client = _Client();
    final api = HttpOverrides.runZoned(
      () => ServerApi(
        const ServerProfile(
          id: 'slow',
          name: 'slow',
          origin: 'http://localhost',
        ),
        '00' * 32,
      ),
      createHttpClient: (_) => client,
    );
    addTearDown(api.close);
    final image = GalleryImage(
      name: 'photo.png',
      path: '/photo.png',
      read: () async {
        await api.call({'op': 'read', 'path': 'photo.png'});
        throw StateError('响应不应完成');
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImageBrowserPanel(initialImages: [image], startInGrid: false),
        ),
      ),
    );
    await tester.pump();
    expect(client.requests, hasLength(1));
    await tester.pump(const Duration(seconds: 21));
    await tester.pumpAndSettle();
    expect(client.requests.first.aborted, isTrue);
    expect(find.text('图片读取超时'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(client.requests, hasLength(2));
    final response = _Response();
    client.requests.last.response.complete(response);
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 15));
      response.body.add([32]);
      await tester.pump();
      expect(response.body.hasListener, isTrue);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(response.body.hasListener, isFalse);
    expect(client.closed, isFalse);
    unawaited(response.body.close());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
