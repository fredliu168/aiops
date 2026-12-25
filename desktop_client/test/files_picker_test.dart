import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart' show SizedBox, ValueKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot, filesWindows;
import 'files_paste_test.dart' show openFiles;

final class _PickedFile extends PlatformFile {
  _PickedFile(this.uri);
  @override
  final Uri uri;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UploadPicker extends FilePickerPlatform {
  _UploadPicker({this.folder});

  final Uri? folder;
  final calls = <String>[];
  final files = <PlatformFile>[];

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls.add('files');
    return files;
  }

  @override
  Future<Uri?> pickDirectory({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls.add('directory');
    return folder;
  }
}

_UploadPicker _installPicker({Uri? folder}) {
  final original = FilePickerPlatform.instance;
  final picker = _UploadPicker(folder: folder);
  FilePickerPlatform.instance = picker;
  addTearDown(() => FilePickerPlatform.instance = original);
  return picker;
}

class _Network extends HttpOverrides {}

// 模拟一个超过旧上限的大文件，首块读完后截断，无需在磁盘创建真实大文件。
class _TruncatedFile extends Fake implements File, RandomAccessFile {
  static const size = 10 * 1024 * 1024 * 1024 + 1;
  final reads = <int>[];
  bool closed = false;

  @override
  Uri get uri => Uri.file('large.bin');
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async => this;
  @override
  Future<int> length() async => size;
  @override
  Future<Uint8List> read(int count) async {
    reads.add(count);
    return Uint8List(reads.length == 1 ? count : 0);
  }

  @override
  Future<void> close() async => closed = true;
}

class _TransferApi extends ServerApi {
  _TransferApi(int port)
    : super(
        ServerProfile(
          id: 'test',
          name: 'loopback',
          origin: 'http://127.0.0.1:$port',
        ),
        '00' * 32,
      );

  final remote = <String, List<int>>{};
  final listed = <String>{};
  final tokens = <String, Map<String, dynamic>>{};
  final offsets = <String, List<int>>{};
  @override
  Future<bool> checkHealth() async => true;
  @override
  void close() {}
  void shutdown() => super.close();

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    switch (operation['op']) {
      case 'home':
      case 'page':
        listed.addAll(remote.keys);
        return <String, dynamic>{
          'workspace': '',
          'home_label': '/data',
          'entries': [
            for (final entry in remote.entries)
              {
                'kind': 'file',
                'name': entry.key,
                'bytes': entry.value.length,
                'permissions': 'rw-------',
                'modified': 1764900000,
              },
          ],
        };
      case 'transfer':
        final token = 'transfer-${tokens.length}';
        tokens[token] = Map<String, dynamic>.from(operation['file'] as Map);
        return {'token': token};
      default:
        return <String, dynamic>{};
    }
  }

  Future<void> respond(HttpRequest req) async {
    final info = tokens[req.headers.value('authorization')!.split(' ').last]!;
    final path = info['path'] as String;
    final offset = int.parse(req.headers.value('x-offset')!);
    final probe = req.headers.value('x-probe') == '1';
    final bytes = await req.fold<List<int>>(
      [],
      (all, chunk) => all..addAll(chunk),
    );
    final data = remote.putIfAbsent(path, () => []);
    final direction = info['direction'];
    if (!probe) (offsets['$direction/$path'] ??= []).add(offset);
    if (direction == 'upload') {
      expect(offset, data.length);
      data.addAll(bytes);
      req.response.write(jsonEncode({'offset': data.length}));
    } else {
      req.response.headers.set('x-total', data.length);
      req.response.headers.set('x-version', 'v1');
      if (!probe) {
        req.response.add(data.skip(offset).take(4 * 1024 * 1024).toList());
      }
    }
    await req.response.close();
  }
}

void main() {
  testWidgets('超过 10 GiB 仍按块校验并报告进度，源文件截断时停止上传', (tester) async {
    final api = CrossWindowApi();
    await boot(tester, api);
    final dynamic panel = tester.state(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_FilesPanel'),
    );
    final file = _TruncatedFile();
    await IOOverrides.runZoned(
      () => expectLater(
        panel.upload('large.bin', ''),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', '源文件已更改'),
        ),
      ),
      createFile: (_) => file,
      fseGetType: (_, _) async => FileSystemEntityType.file,
    );
    const chunk = 4 * 1024 * 1024;
    expect(file.reads, [chunk, chunk]);
    expect(file.closed, isTrue);
    expect(panel.activity, startsWith('校验 large.bin'));
    expect(panel.progress, chunk / _TruncatedFile.size);
    expect(api.calls.where((op) => op['op'] == 'transfer'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('工具栏上传多文件，分块下载同名文件时保留本地原件', (tester) async {
    final root = Directory.systemTemp.createTempSync('xx-transfer-');
    final cache = Directory('${root.path}/cache')..createSync();
    final out = Directory('${root.path}/out')..createSync();
    const name = '报告 sample.bin';
    const chunk = 4 * 1024 * 1024;
    final data = Uint8List.fromList(List.generate(chunk + 127, (i) => i % 251));
    final original = File('${out.path}/$name')..writeAsStringSync('keep me');
    final copy = File('${out.path}/报告 sample (1).bin');
    final input = File('${root.path}/$name')..writeAsBytesSync(data);
    final empty = File('${root.path}/empty.txt')..createSync();
    final picker = _installPicker(folder: out.uri);
    picker.files.addAll([_PickedFile(input.uri), _PickedFile(empty.uri)]);
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(channel, (call) async => cache.path);
    late HttpServer server;
    late _TransferApi api;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      api = HttpOverrides.runWithHttpOverrides(
        () => _TransferApi(server.port),
        _Network(),
      );
      server.listen(api.respond);
    });
    addTearDown(() async {
      api.shutdown();
      await server.close(force: true);
      messenger.setMockMethodCallHandler(channel, null);
      root.deleteSync(recursive: true);
    });
    await openFiles(tester, api);
    Future<void> transfer(String label, bool Function() done) async {
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip(label));
        for (var i = 0; i < 250 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      });
      await tester.pumpAndSettle();
      expect(done(), isTrue, reason: label);
    }

    await transfer('上传文件', () => api.listed.contains('empty.txt'));
    expect(api.remote[name], data);
    expect(api.remote['empty.txt'], isEmpty);
    expect(api.offsets['upload/empty.txt'], [0]);
    expect(api.offsets['upload/$name'], [0, chunk]);
    // 旧客户端的续传 ID 为 SHA256(各块十六进制摘要的拼接)，空文件也须兼容。
    expect(api.tokens.values.map((file) => file['id']), [
      '619417c3be044d68d176e73c721c445148b3caf203da9b10fe01cf0bc69836ba',
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    ]);
    await tester.tap(find.text(name));
    await tester.pumpAndSettle();
    await transfer('下载所选', copy.existsSync);
    expect(api.offsets['download/$name'], [0, chunk]);
    expect(original.readAsStringSync(), 'keep me');
    expect(copy.readAsBytesSync(), data);
    expect(picker.calls, ['files', 'directory']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Windows 文件管理的上传菜单和宽屏按钮能打开选择器，取消后不发起传输', (tester) async {
    final picker = _installPicker();
    final api = CrossWindowApi();
    await boot(tester, api);
    for (final label in ['上传文件', '上传文件夹']) {
      await tester.tap(find.byTooltip('文件管理操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(picker.calls, ['files', 'directory']);
    await tester.tap(find.byTooltip('上传文件'));
    await tester.pumpAndSettle();
    expect(picker.calls.last, 'files');

    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('最大化')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('上传文件夹'));
    await tester.pumpAndSettle();
    expect(picker.calls, ['files', 'directory', 'files', 'directory']);
    expect(find.byKey(const ValueKey('file-transfers')), findsNothing);
    expect(api.calls.where((op) => op['op'] == 'transfer'), isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows 选择带末尾分隔符的目录 URI 后按原名上传空目录', (tester) async {
    final folder = Directory.systemTemp.createTempSync('星巡 上传-');
    addTearDown(() => folder.deleteSync());
    _installPicker(folder: Uri.directory(folder.path));
    final api = CrossWindowApi();
    await boot(tester, api);
    await tester.tap(find.byTooltip('文件管理操作'));
    await tester.pumpAndSettle();
    api.calls.clear();
    // 真实目录遍历结束后客户端会刷新远程列表。
    await tester.runAsync(() async {
      await tester.tap(find.text('上传文件夹'));
      for (var i = 0; i < 100; i++) {
        if (api.calls.any((op) => op['op'] == 'home')) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await tester.pumpAndSettle();
    final created = api.calls.where((op) => op['op'] == 'mkdir');
    expect(created.map((op) => op['path']), [
      folder.path.split(Platform.pathSeparator).last,
    ]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
