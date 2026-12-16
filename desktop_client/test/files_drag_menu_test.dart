import 'dart:convert';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:re_editor/re_editor.dart' show CodeEditor;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

class FilesApi extends Fake implements ServerApi {
  final calls = <Map<String, Object?>>[];

  @override
  Future<bool> checkHealth() async => true;
  @override
  void close() {}
  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    calls.add(operation);
    return switch (operation['op']) {
      'serverstatus' => <String, dynamic>{},
      'shell' => <String, dynamic>{'code': 0, 'stdout': ''},
      'playground_config' => <String, dynamic>{'model': '', 'models': []},
      'docker' => <dynamic>[],
      'move' => true,
      'read' => {'data': base64Encode(utf8.encode('hello'))},
      'edit' => true,
      'home' || 'page' => <String, dynamic>{
        'workspace': '',
        'home_label': '/home',
        'entries': <Map<String, dynamic>>[
          {
            'kind': 'dir',
            'name': 'sub',
            'permissions': 'drwxr-xr-x',
            'modified': 0,
          },
          {
            'kind': 'file',
            'name': 'a.txt',
            'bytes': 12,
            'permissions': '-rw-r--r--',
            'modified': 0,
          },
        ],
      },
      _ => <String, dynamic>{},
    };
  }
}

Future<void> openFilesPanel(
  WidgetTester tester,
  FilesApi api, {
  bool desktop = false,
}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  const profile = ServerProfile(
    id: 'test',
    name: '测试服务器',
    origin: 'http://localhost',
    rememberSecret: true,
  );
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
    'ui.desktop': desktop,
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(
    desktop
        ? XingxunDesktopApp(createApi: (_, _) => api)
        : MaterialApp(home: DesktopHome(createApi: (_, _) => api)),
  );
  Future<void> advance() async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
  }

  await tester.pumpAndSettle();
  if (desktop) await openServersFromDesktop(tester);
  await tester.tap(find.byTooltip('点击连接管理'));
  await advance();
  if (desktop) {
    await tester.tap(find.byTooltip('文件管理'));
  } else {
    await tester.tap(find.text('文件管理'));
  }
  await advance();
  await tester.tap(find.byTooltip('列表视图'));
  await tester.pumpAndSettle();
}

void main() {
  final originalClipboardReader = readClipboardPaths;
  setUp(() {
    readClipboardPaths = () async => [];
  });
  tearDown(() {
    readClipboardPaths = originalClipboardReader;
  });

  testWidgets('桌面编辑器保持打开且可从 Dock 切回', (tester) async {
    await openFilesPanel(tester, FilesApi(), desktop: true);
    final row = find.widgetWithText(ListTile, 'a.txt');
    final menu = tester.widget<MacMenuButton<String>>(
      find.descendant(of: row, matching: find.byType(MacMenuButton<String>)),
    );
    menu.onSelected!('edit');
    await tester.pumpAndSettle();
    final original = tester.state(find.byType(FileCodeEditorWindow));
    expect(find.byTooltip('a.txt'), findsOneWidget);
    await tester.tap(find.byTooltip('文件管理'));
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(FileCodeEditorWindow)), same(original));
    await tester.tap(find.byTooltip('a.txt'));
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(FileCodeEditorWindow)), same(original));
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pumpAndSettle();
    expect(find.byType(FileCodeEditorWindow), findsNothing);
    expect(find.byTooltip('a.txt'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets('文件编辑多开且只保存当前窗口，背景可操作', (tester) async {
    final api = FilesApi();
    await openFilesPanel(tester, api);
    final row = find.widgetWithText(ListTile, 'a.txt');
    final menu = tester.widget<MacMenuButton<String>>(
      find.descendant(of: row, matching: find.byType(MacMenuButton<String>)),
    );
    final barriers = find.byType(ModalBarrier).evaluate().length;
    menu.onSelected!('edit');
    await tester.pumpAndSettle();
    expect(find.byType(FileCodeEditorWindow), findsOneWidget);
    expect(find.byType(ModalBarrier).evaluate().length, barriers);
    menu.onSelected!('edit');
    await tester.pumpAndSettle();
    expect(find.byType(FileCodeEditorWindow), findsNWidgets(2));
    final editors = tester
        .widgetList<CodeEditor>(find.byType(CodeEditor))
        .toList();
    editors[1].controller!.text = 'second window';
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    final saves = api.calls.where((op) => op['op'] == 'edit').toList();
    expect(saves, hasLength(1));
    expect(saves.single['text'], 'second window');
    await tester.tap(find.widgetWithText(TextButton, '文件管理'));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    expect(api.calls.where((op) => op['op'] == 'edit'), hasLength(1));
    await tester.pumpAndSettle();
    expect(find.byType(FileCodeEditorWindow), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets('空白处菜单可新建文件夹和文件', (tester) async {
    final api = FilesApi();
    await openFilesPanel(tester, api);
    Future<void> advance() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    }

    final surface = find.byKey(const ValueKey('file-blank-surface'));
    Future<void> menu(String item) async {
      final rect = tester.getRect(surface);
      await tester.tapAt(
        Offset(rect.center.dx, rect.bottom - 25),
        buttons: kSecondaryButton,
      );
      await advance();
      expect(find.text('粘贴'), findsNothing);
      await tester.tap(find.text(item));
      await advance();
    }

    await menu('新建文件夹');
    await tester.enterText(
      find.descendant(
        of: find.byType(MacDialog),
        matching: find.byType(TextField),
      ),
      'new-folder',
    );
    await tester.tap(find.text('确定'));
    await advance();
    expect(
      api.calls.any((op) => op['op'] == 'mkdir' && op['path'] == 'new-folder'),
      isTrue,
    );
    await menu('新增文件');
    await tester.enterText(
      find.descendant(
        of: find.byType(MacDialog),
        matching: find.byType(TextField),
      ),
      'new.txt',
    );
    await tester.tap(find.text('确定'));
    await advance();
    await tester.enterText(
      find.descendant(
        of: find.byType(MacDialog),
        matching: find.byType(TextField),
      ),
      'hello',
    );
    await tester.tap(find.text('确定'));
    await advance();
    expect(
      api.calls.any(
        (op) =>
            op['op'] == 'upload' &&
            op['path'] == 'new.txt' &&
            op['data'] == base64Encode(utf8.encode('hello')),
      ),
      isTrue,
    );
  });

  testWidgets('子目录删除文件后原位更新列表', (tester) async {
    final api = FilesApi();
    await openFilesPanel(tester, api);
    Future<void> advance() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
    }

    await tester.tap(find.widgetWithText(ListTile, 'sub'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await advance();
    api.calls.clear();
    await tester.tapAt(
      tester.getCenter(find.text('a.txt')),
      buttons: kSecondaryButton,
    );
    await advance();
    await tester.tap(find.text('删除'));
    await advance();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await advance();

    expect(
      api.calls.singleWhere((op) => op['op'] == 'delete')['path'],
      'sub/a.txt',
    );
    expect(api.calls.where((op) => op['op'] == 'home'), isEmpty);
    expect(find.text('a.txt'), findsNothing);
    expect(find.widgetWithText(ListTile, 'sub'), findsOneWidget);
  });

  testWidgets('鼠标右键文件行弹出下载、删除、编辑、重命名菜单', (tester) async {
    final api = FilesApi();
    await openFilesPanel(tester, api);
    expect(find.text('a.txt'), findsOneWidget);

    await tester.tapAt(
      tester.getCenter(find.text('a.txt')),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    for (final label in ['预览', '编辑文本', '重命名', '下载', '删除']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('目录行右键也给重命名，目录可改名', (tester) async {
    final api = FilesApi();
    await openFilesPanel(tester, api);
    await tester.tapAt(
      tester.getCenter(find.widgetWithText(ListTile, 'sub')),
      buttons: kSecondaryButton,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('把文件拖到目录行会发移动请求', (tester) async {
    final api = FilesApi();
    await openFilesPanel(tester, api);

    final from = tester.getCenter(find.text('a.txt'));
    final to = tester.getCenter(find.widgetWithText(ListTile, 'sub'));
    final gesture = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.moveTo(to);
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final moves = api.calls.where((call) => call['op'] == 'move').toList();
    expect(moves, isNotEmpty, reason: '拖动后应调用 move');
    expect(moves.last['path'], 'a.txt');
    expect(moves.last['target'], 'sub');
    expect(tester.takeException(), isNull);
  });
}
