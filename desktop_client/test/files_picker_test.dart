import 'dart:io';

import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter/widgets.dart' show SizedBox, ValueKey;
import 'package:flutter_test/flutter_test.dart';

import 'files_cross_window_test.dart' show CrossWindowApi, boot, filesWindows;

class _UploadPicker extends FilePickerPlatform {
  _UploadPicker({this.folder});

  final Uri? folder;
  final calls = <String>[];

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
    return [];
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

void main() {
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

    await tester.tap(
      find.descendant(of: filesWindows(), matching: find.byTooltip('最大化')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('上传文件夹'));
    await tester.pumpAndSettle();
    expect(picker.calls, ['files', 'directory', 'directory']);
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
