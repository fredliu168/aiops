import 'dart:convert';

import 'package:flutter/services.dart' show SystemChannels;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_window_test.dart' show WindowApi, windowsByKey;
import 'support/desktop.dart';

class NginxApi extends WindowApi {
  NginxApi()
    : super(
        const ServerProfile(
          id: 'test',
          name: '测试服务器',
          origin: 'http://localhost',
          rememberSecret: true,
        ),
      );
  String? failure;
  bool unavailable = false;
  final checks = <bool>[];
  final deletes = <Map<String, Object?>>[];
  final reads = <String>[];
  final uploads = <String>[];

  @override
  Future<dynamic> call(Map<String, Object?> op, {String prefix = ''}) async {
    switch (op['op']) {
      case 'page':
        if (unavailable) throw StateError('access denied');
        final path = op['path'];
        final firstPage = path == 'etc/nginx/conf.d' && op['after'] == null;
        return {
          'entries': <Map<String, dynamic>>[
            if (path == 'etc/nginx') ...[
              {'kind': 'file', 'name': 'nginx.conf'},
              {'kind': 'file', 'name': 'other.conf'},
            ] else if (firstPage) ...[
              {'kind': 'file', 'name': 'app.conf.bak'},
              {'kind': 'dir', 'name': 'folder.conf'},
            ] else if (path == 'etc/nginx/conf.d' && op['after'] == 'next') ...[
              if (deletes.isEmpty) {'kind': 'file', 'name': 'app.conf'},
              for (final file in uploads)
                {'kind': 'file', 'name': file.split('/').last},
            ] else if (path == 'etc/nginx/sites-available') ...[
              {'kind': 'file', 'name': 'default'},
              {'kind': 'link', 'name': 'link.conf'},
              {'kind': 'file', 'name': '../invalid'},
            ],
          ],
          if (firstPage) 'next': 'next',
        };
      case 'read':
        reads.add(op['path'] as String);
        return {'data': base64Encode(utf8.encode('server {}'))};
      case 'upload':
        uploads.add(op['path'] as String);
        return true;
      case 'nginxcheck':
        checks.add(op['reload'] as bool);
        if (failure != null) throw StateError(failure!);
        return {'message': 'nginx: syntax is ok'};
      case 'delete':
        deletes.add(op);
        return true;
      default:
        return super.call(op, prefix: prefix);
    }
  }
}

Future<NginxApi> openNginx(WidgetTester tester, {bool dark = false}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final api = NginxApi();
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([api.profile.toJson()]),
    'ui.desktop': true,
    'ui.dark': dark,
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(XingxunDesktopApp(createApi: (_, _) => api));
  await tester.pumpAndSettle();
  await openServersFromDesktop(tester);
  await _tap(tester, find.byTooltip('点击连接管理'));
  await _tap(tester, find.byTooltip('Nginx 配置'));
  return api;
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _openConfirmation(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  // 等待弹窗入场。请求完成前的进度条可能一直在播放。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  expect(find.byType(MacDialog), findsOneWidget);
}

Finder _inDialog(Finder target) =>
    find.descendant(of: find.byType(MacDialog), matching: target);

void main() {
  testWidgets('Nginx 所有目录读取失败时显示错误，重新检测后恢复列表', (tester) async {
    final api = await openNginx(tester);
    api.unavailable = true;
    final window = find.ancestor(
      of: find.text('Nginx 配置'),
      matching: windowsByKey(),
    );
    await _tap(
      tester,
      find.descendant(of: window, matching: find.byTooltip('刷新')),
    );
    expect(find.text('列表加载失败'), findsOneWidget);
    expect(find.text('0 个配置文件'), findsNothing);
    expect(find.text('无可显示的配置文件'), findsNothing);
    expect(find.text('检查并重载'), findsNothing);
    api.unavailable = false;
    await _tap(tester, find.text('重新检测'));
    expect(find.text('nginx.conf'), findsOneWidget);
    expect(find.text('重新检测'), findsNothing);
  });

  testWidgets('窗口缩到 420 × 280，目录菜单和搜索仍能筛选文件，检查失败后仍可操作', (tester) async {
    final api = await openNginx(tester, dark: true);
    final window = find.ancestor(
      of: find.text('Nginx 配置'),
      matching: windowsByKey(),
    );
    final key = tester.widget(window).key! as ValueKey<String>;
    final id = key.value.substring('desktop-window-'.length);
    final handle = find.byKey(ValueKey('resize-$id-1.0-1.0'));
    final search = find.descendant(
      of: window,
      matching: find.byType(TextField),
    );
    await _tap(tester, find.text('conf.d'));
    expect(find.text('nginx.conf'), findsNothing);
    await tester.enterText(search, 'APP');
    await tester.pumpAndSettle();
    expect(find.text('app.conf'), findsOneWidget);
    await tester.dragFrom(tester.getCenter(handle), const Offset(-720, -490));
    await tester.pumpAndSettle();
    expect(tester.getSize(window), const Size(420, 280));
    expect(find.text('app.conf'), findsOneWidget);
    await _tap(tester, find.byTooltip('配置目录'));
    await _tap(
      tester,
      find.widgetWithText(CheckedPopupMenuItem<String>, 'sites-available'),
    );
    expect(find.text('没有匹配的配置文件'), findsOneWidget);
    await _tap(tester, find.byTooltip('清除搜索'));
    expect(find.text('default'), findsOneWidget);
    expect(find.text('app.conf'), findsNothing);
    expect(api.reads, isEmpty);
    api.failure = 'nginx: configuration test failed\n' * 35;
    await _tap(tester, find.byTooltip('检查配置'));
    expect(api.checks, [false]);
    expect(find.text('操作失败'), findsOneWidget);
    for (final action in ['新建配置', '检查并重载', '复制结果', '关闭结果']) {
      expect(find.byTooltip(action).hitTestable(), findsOneWidget);
    }
    await _tap(tester, find.byTooltip('关闭结果'));
    expect(find.text('default').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('按三个目录的规则筛选配置文件，打开分页返回的配置', (tester) async {
    final api = await openNginx(tester);
    for (final name in ['nginx.conf', 'app.conf', 'default']) {
      expect(find.text(name), findsOneWidget);
    }
    for (final name in [
      'other.conf',
      'app.conf.bak',
      'folder.conf',
      'link.conf',
      '../invalid',
    ]) {
      expect(find.text(name), findsNothing);
    }
    expect(api.reads, isEmpty);
    await _tap(tester, find.text('app.conf'));
    expect(api.reads, ['etc/nginx/conf.d/app.conf']);
    final editor = tester.widget<FileCodeEditorWindow>(
      find.byType(FileCodeEditorWindow),
    );
    expect(editor.path, '/etc/nginx/conf.d/app.conf');
    expect(editor.initialText, 'server {}');
    expect(editor.allowAppend, isTrue);
    await _tap(
      tester,
      find.descendant(
        of: find.byType(FileCodeEditorWindow),
        matching: find.byTooltip('关闭'),
      ),
    );
    expect(find.byType(FileCodeEditorWindow), findsNothing);
  });

  testWidgets('新建配置自动补齐扩展名，保存后刷新列表且不重载', (tester) async {
    final api = await openNginx(tester, dark: true);
    await _tap(tester, find.text('sites-available'));
    await _tap(tester, find.byTooltip('新建配置'));
    final editor = find.byType(FileCodeEditorWindow);
    final filename = find.descendant(
      of: editor,
      matching: find.byType(TextField),
    );
    expect(Theme.of(tester.element(filename)).brightness, Brightness.dark);
    await tester.enterText(filename, 'demo');
    await tester.pump();
    expect(
      tester.widget<FileCodeEditorWindow>(editor).path,
      '/etc/nginx/conf.d/demo.conf',
    );
    await _tap(tester, find.descendant(of: editor, matching: find.text('保存')));
    expect(api.uploads, ['etc/nginx/conf.d/demo.conf']);
    expect(editor, findsNothing);
    expect(find.text('demo.conf'), findsOneWidget);
    expect(api.checks, isEmpty);
  });

  testWidgets('检查配置只执行检查，结果可复制，重载需确认', (tester) async {
    final api = await openNginx(tester, dark: true);
    final messenger = tester.binding.defaultBinaryMessenger;
    String? copied;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await _tap(tester, find.byTooltip('检查配置'));
    expect(api.checks, [false]);
    expect(find.text('配置检查通过'), findsOneWidget);
    expect(find.text('nginx: syntax is ok'), findsOneWidget);
    await _tap(tester, find.byTooltip('复制结果'));
    expect(copied, '配置检查通过\nnginx: syntax is ok');
    await _tap(tester, find.byTooltip('关闭结果'));
    expect(find.text('nginx: syntax is ok'), findsNothing);
    for (final action in ['取消', '检查并重载']) {
      await _openConfirmation(tester, find.byTooltip('检查并重载'));
      expect(api.checks, [false]);
      await _tap(tester, _inDialog(find.text(action)));
    }
    expect(api.checks, [false, true]);
    expect(find.text('已重载 Nginx'), findsOneWidget);
  });

  testWidgets('取消不会删除配置，确认后仅删除目标文件并刷新列表', (tester) async {
    final api = await openNginx(tester);
    for (final action in ['取消', '删除']) {
      await _openConfirmation(tester, find.byTooltip('删除 app.conf'));
      expect(api.deletes, isEmpty);
      expect(
        _inDialog(find.textContaining('/etc/nginx/conf.d/app.conf')),
        findsOneWidget,
      );
      await _tap(tester, _inDialog(find.text(action)));
    }
    expect(api.deletes.single['path'], 'etc/nginx/conf.d/app.conf');
    expect(api.deletes.single['recursive'], isFalse);
    expect(find.text('app.conf'), findsNothing);
    expect(find.text('nginx.conf'), findsOneWidget);
    expect(api.checks, isEmpty);
  });
}
