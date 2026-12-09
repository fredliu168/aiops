import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  final origin = Platform.environment['BROWSER_PROXY_TEST_ORIGIN'];
  final secret = Platform.environment['BROWSER_PROXY_TEST_KEY'];
  final helper = Platform.environment['BROWSER_NATIVE_TEST_HELPER'];
  test(
    '原生 WebKit 经客户端 SOCKS 与服务器加载完整 HTTPS 页面',
    () async {
      final api = ServerApi(
        ServerProfile(
          id: 'native',
          name: 'native',
          origin: origin!,
          allowInvalidCertificate: true,
        ),
        secret!,
      );
      final errors = <String>[];
      final proxy = BrowserProxyServer(
        api,
        onError: (error) {
          errors.add(error);
        },
      );
      await proxy.start();
      await BrowserProxyTickets.forApi(api).warm();
      addTearDown(() async {
        await proxy.close();
        api.close();
      });
      final temporary = await Directory.systemTemp.createTemp(
        'browser-native-probe-',
      );
      addTearDown(() => temporary.delete(recursive: true));
      final executable = helper ?? '${temporary.path}/browser-probe';
      if (helper == null) {
        final compiled = await Process.run(
          'xcrun',
          [
            'swiftc',
            'test/support/browser_proxy_probe.swift',
            '-o',
            executable,
          ],
          environment: {
            'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
          },
        );
        expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
      }
      final customUrls = Platform.environment['BROWSER_PROXY_TEST_URLS'];
      final urls = customUrls != null
          ? customUrls.split('\n')
          : Platform.environment['BROWSER_PROXY_TEST_LOOPBACK'] == '1'
          ? ['http://127.0.0.1:8010/health', 'http://localhost:8010/health']
          : ['https://example.com', 'https://www.baidu.com'];
      for (final url in urls) {
        final uri = Uri.parse(url);
        await proxy.ensureLoopback(uri.host, uri.port);
        final result = await Process.run(executable, [
          '${proxy.port}',
          proxy.password,
          url,
          if (Platform.environment['BROWSER_NATIVE_NO_CANCEL'] != '1') 'cancel',
        ]);
        expect(
          result.exitCode,
          0,
          reason: '$url ${result.stdout} ${result.stderr} $errors',
        );
      }
      expect(errors, isEmpty);
    },
    skip: origin == null || secret == null || !Platform.isMacOS,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
