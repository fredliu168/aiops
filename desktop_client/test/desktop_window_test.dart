import 'dart:convert';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

import 'support/desktop.dart';

class WindowApi extends ServerApi {
  WindowApi(
    ServerProfile profile, {
    this.mac = false,
    this.windows = false,
    this.linux = false,
  }) : super(profile, '00' * 32);
  final bool mac, windows, linux;
  @override
  Future<bool> checkHealth() async => true;

  @override
  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    return switch (operation['op']) {
      'serverstatus' => <String, dynamic>{
        'host': 'demo',
        if (mac) 'platform': 'macos',
        if (linux) ...{'platform': 'linux', 'nativeDesktop': true},
        if (windows) ...{'platform': 'windows', 'desktopOnly': true},
        'kernel': '6.1',
        'uptime': 60,
        'load': ['0.1', '0.1', '0.1'],
        'memory': 1,
        'available': 1,
        'disk': 1,
        'diskUsed': 0,
      },
      'shell' => <String, dynamic>{'stdout': ''},
      'home' || 'page' => <String, dynamic>{
        'entries': <dynamic>[],
        'workspace': '',
        'home_label': '/data',
      },
      _ => <String, dynamic>{},
    };
  }
}

Finder windowsByKey() => find.byWidgetPredicate(
  (widget) =>
      widget.key is ValueKey<String> &&
      (widget.key! as ValueKey<String>).value.startsWith('desktop-window-'),
);

/// 文件管理所在的那个窗口（桌面模式会同时开着服务器窗口）。
Finder filesWindow() => find.ancestor(
  of: find.byKey(const ValueKey('file-blank-surface')),
  matching: windowsByKey(),
);

/// 窗口内容容器的 key 形如 desktop-window-3，缩放把手 key 形如 resize-3-1.0-1.0。
String filesWindowId(WidgetTester tester) {
  final widget = tester.widget<Widget>(filesWindow().first);
  final value = (widget.key! as ValueKey<String>).value;
  return value.substring('desktop-window-'.length);
}

Finder resizeHandle({required double x, required double y}) =>
    find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith('resize-') &&
          (widget.key! as ValueKey<String>).value.endsWith('-$x-$y'),
    );

List<String> visibleDockOrder(WidgetTester tester) {
  final tiles = find.byWidgetPredicate(
    (widget) =>
        widget is Draggable &&
        widget.key is ValueKey<String> &&
        (widget.key! as ValueKey<String>).value.startsWith('dock-'),
  );
  final ids = [
    for (final element in tiles.evaluate())
      (element.widget.key! as ValueKey<String>).value.substring(5),
  ];
  ids.sort(
    (a, b) => tester
        .getCenter(find.byKey(ValueKey('dock-$a')))
        .dx
        .compareTo(tester.getCenter(find.byKey(ValueKey('dock-$b'))).dx),
  );
  return ids;
}

Future<void> openDesktopWindow(
  WidgetTester tester, {
  bool mac = false,
  bool windows = false,
  bool linux = false,
}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final profile = ServerProfile(
    id: 'test',
    name: '测试服务器',
    origin: windows || linux ? 'https://localhost' : 'http://localhost',
    rememberSecret: true,
  );
  SharedPreferences.setMockInitialValues({
    'xingxun.desktop.servers.v1': jsonEncode([profile.toJson()]),
    'ui.desktop': true,
  });
  FlutterSecureStorage.setMockInitialValues({'server-key-test': 'test'});
  await tester.pumpWidget(
    XingxunDesktopApp(
      createApi: (profile, _) =>
          WindowApi(profile, mac: mac, windows: windows, linux: linux),
    ),
  );
  await tester.pumpAndSettle();
  await openServersFromDesktop(tester);
  await tester.tap(find.byTooltip('点击连接管理'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// 桌面模式下点击 Dock 里的文件管理。
Future<void> tapFilesDock(WidgetTester tester) async {
  await tester.tap(find.byTooltip('文件管理'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Dock 全部收起后可以拖回应用', (tester) async {
    SharedPreferences.setMockInitialValues({
      'ui.desktop': true,
      'ui.dockApps': <String>[
        'servers',
        'overview',
        'files',
        'nginx',
        'playground',
        'music',
        'image-viewer',
        'docker',
        'shell',
        'browser',
        'system',
        'remote-desktop',
      ],
    });
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dock-apps')));
    await tester.pumpAndSettle();
    final source = find.byKey(const Key('apps-music'));
    final target = find.byKey(const Key('dock-empty'));
    await tester.drag(
      source,
      tester.getCenter(target) - tester.getCenter(source),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('dock-music')), findsOneWidget);
  });
  testWidgets('Apps 默认分组、内部排序、拖出及拖入后重启保留', (tester) async {
    await openDesktopWindow(tester, mac: true);
    Finder icon(String key) => find.byKey(ValueKey(key));
    Future<void> showApps() async {
      await tester.tap(icon('dock-apps'));
      await tester.pumpAndSettle();
    }

    Future<void> move(String from, String to) async {
      final start = tester.getCenter(icon(from));
      final end = tester.getCenter(icon(to));
      final gesture = await tester.startGesture(start);
      await gesture.moveTo(Offset.lerp(start, end, .5)!);
      await tester.pump();
      await gesture.moveTo(end);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await showApps();
    expect(icon('apps-music'), findsOneWidget);
    expect(icon('apps-image-viewer'), findsOneWidget);
    await move('apps-remote-desktop', 'apps-image-viewer');
    expect(
      tester.getCenter(icon('apps-remote-desktop')).dx,
      lessThan(tester.getCenter(icon('apps-image-viewer')).dx),
    );
    await move('apps-remote-desktop', 'dock-files');
    expect(icon('dock-remote-desktop'), findsOneWidget);
    await move('dock-browser', 'dock-apps');
    expect(icon('dock-browser'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    await showApps();
    expect(icon('apps-browser'), findsOneWidget);
    expect(icon('apps-remote-desktop'), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getStringList('ui.dockApps'),
      isNot(contains('remote-desktop')),
    );
  });
  testWidgets('Apps 图标与 Dock 图标等大，默认左边第二个并可拖动保存', (tester) async {
    await openDesktopWindow(tester);
    final apps = find.byKey(const ValueKey('dock-apps'));
    final files = find.byKey(const ValueKey('dock-files'));
    final system = find.byKey(const ValueKey('dock-system'));
    expect(apps, findsOneWidget);

    final ids = visibleDockOrder(tester);
    expect(ids[1], 'apps');
    expect(ids.last, 'system');
    expect(ids.first, 'servers');
    expect(
      tester.getSize(find.byKey(const ValueKey('apps-artwork'))),
      const Size.square(47),
    );
    expect(tester.getSize(find.byTooltip('Apps')), const Size(58, 58));
    expect(
      tester.getSize(find.byTooltip('Apps')),
      tester.getSize(find.byTooltip('文件管理')),
    );
    expect(tester.getSize(apps), tester.getSize(system));

    final start = tester.getCenter(apps);
    final end = tester.getCenter(files);
    final gesture = await tester.startGesture(start);
    await gesture.moveTo(Offset.lerp(start, end, .5)!);
    await tester.pump();
    await gesture.moveTo(end);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('拖动图标可在 Apps 和 Dock 之间移动'), findsNothing);

    final prefs = await SharedPreferences.getInstance();
    final order = prefs.getStringList('ui.dockOrder')!;
    expect(order.indexOf('apps'), order.indexOf('files') + 1);
    expect(tester.getCenter(apps).dx, greaterThan(tester.getCenter(files).dx));

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.byKey(const ValueKey('dock-apps'))).dx,
      greaterThan(
        tester.getCenter(find.byKey(const ValueKey('dock-files'))).dx,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('dock-apps')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('apps-music')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets('旧版 Dock 顺序升级后 Apps 位于左边第二个', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'ui.desktop': true,
      'ui.dockOrder': <String>[
        'files',
        'servers',
        'overview',
        'playground',
        'nginx',
        'shell',
        'docker',
        'browser',
        'system',
        'music',
        'image-viewer',
        'remote-desktop',
      ],
    });
    await tester.pumpWidget(const XingxunDesktopApp());
    await tester.pumpAndSettle();
    final ids = visibleDockOrder(tester);
    expect(ids.first, 'files');
    expect(ids[1], 'apps');
    expect(ids.last, 'system');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets('Windows 专用服务端直接打开远程桌面，原生与 RDP 分别显示参数', (tester) async {
    await openDesktopWindow(tester, windows: true);
    await tester.pumpAndSettle();
    expect(frontDesktopSection.value, 'remote-desktop');
    expect(find.byKey(const Key('dock-remote-desktop')), findsOneWidget);
    expect(find.byKey(const Key('dock-files')), findsNothing);
    expect(find.byKey(const Key('dock-shell')), findsNothing);
    expect(find.text('Windows'), findsOneWidget);
    expect(find.text('分辨率'), findsOneWidget);
    expect(find.text('服务器端口'), findsNothing);
    expect(find.text('VNC'), findsNothing);
    await tester.tap(find.text('RDP'));
    await tester.pumpAndSettle();
    expect(find.text('3389'), findsOneWidget);
    expect(find.text('RDP 登录密码'), findsOneWidget);
    await tester.tap(find.text('Windows'));
    await tester.pumpAndSettle();
    expect(find.text('RDP 登录密码'), findsNothing);
    expect(find.text('刷新率'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Linux 图形会话在 Apps 中直接进入原生桌面设置', (tester) async {
    const decoder = MethodChannel('simutil/h264');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(decoder, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(decoder, null));
    await openDesktopWindow(tester, linux: true);
    await tester.tap(find.byKey(const Key('dock-apps')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('apps-remote-desktop')));
    await tester.pumpAndSettle();
    expect(find.text('Linux'), findsOneWidget);
    expect(find.textContaining('X11'), findsOneWidget);
    expect(find.text('分辨率'), findsOneWidget);
    expect(find.text('刷新率'), findsOneWidget);
    expect(find.text('服务器端口'), findsNothing);
    expect(find.text('VNC 专用密码'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('Mac server adds remote desktop to Dock', (tester) async {
    await openDesktopWindow(tester, mac: true);
    final remote = find.byKey(const ValueKey('dock-remote-desktop'));
    final before = windowsByKey().evaluate().length;
    expect(remote, findsNothing);
    await tester.tap(find.byKey(const Key('dock-apps')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('apps-remote-desktop')));
    await tester.pumpAndSettle();
    expect(windowsByKey(), findsNWidgets(before + 1));
    expect(find.text('请先通过 HTTPS 连接服务器。'), findsOneWidget);
    await tapFilesDock(tester);
    expect(frontDesktopSection.value, 'files');
    await tester.tap(remote);
    await tester.pumpAndSettle();
    expect(frontDesktopSection.value, 'remote-desktop');
    expect(windowsByKey(), findsNWidgets(before + 1));
  });
  testWidgets('Playground 适应最小桌面窗体，发送按钮仍在窗内', (tester) async {
    await openDesktopWindow(tester);
    expect(find.byKey(const ValueKey('dock-remote-desktop')), findsNothing);
    await tester.tap(find.byTooltip('Playground'));
    await tester.pumpAndSettle();
    final panel = find.byType(PlaygroundPanel);
    final window = find.ancestor(of: panel, matching: windowsByKey());
    final key = tester.widget(window).key! as ValueKey<String>;
    final id = key.value.substring('desktop-window-'.length);
    final handle = find.byKey(ValueKey('resize-$id-1.0-1.0'));
    await tester.dragFrom(tester.getCenter(handle), const Offset(-720, -490));
    await tester.pumpAndSettle();
    expect(tester.getSize(window), const Size(420, 280));
    expect(tester.getSize(panel), const Size(420, 236));
    expect(find.byTooltip('收起目录'), findsNothing);
    expect(find.byTooltip('发送').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('最大化后拖边缘可以还原并缩放', (tester) async {
    await openDesktopWindow(tester);
    await tapFilesDock(tester);

    final before = tester.getRect(filesWindow());
    await tester.tap(
      find.descendant(of: filesWindow(), matching: find.byTooltip('最大化')),
    );
    await tester.pumpAndSettle();
    final maximized = tester.getRect(filesWindow());
    expect(maximized.width, greaterThan(before.width));
    expect(maximized.height, greaterThan(before.height));
    expect(
      find.descendant(of: filesWindow(), matching: find.byTooltip('最大化')),
      findsNothing,
    );

    // 拖右下角：应该先还原成普通窗口，再按拖动量缩小。
    final handle = find.byKey(
      ValueKey('resize-${filesWindowId(tester)}-1.0-1.0'),
    );
    expect(handle, findsOneWidget);
    final start = tester.getCenter(handle);
    await tester.dragFrom(start, const Offset(-200, -150));
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: filesWindow(), matching: find.byTooltip('最大化')),
      findsOneWidget,
      reason: '拖动后应退出最大化',
    );
    final resized = tester.getRect(filesWindow());
    expect(resized.width, lessThan(maximized.width));
    expect(resized.height, lessThan(maximized.height));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('最大化后拖标题栏可以还原并移动', (tester) async {
    await openDesktopWindow(tester);
    await tapFilesDock(tester);

    await tester.tap(
      find.descendant(of: filesWindow(), matching: find.byTooltip('最大化')),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: filesWindow(), matching: find.byTooltip('最大化')),
      findsNothing,
    );

    final title = find.descendant(
      of: filesWindow(),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith('window-title-'),
      ),
    );
    final start = tester.getCenter(title);
    await tester.dragFrom(start, const Offset(120, 80));
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: filesWindow(), matching: find.byTooltip('最大化')),
      findsOneWidget,
      reason: '拖动后应退出最大化',
    );
    final moved = tester.getRect(filesWindow());
    expect(moved.left, greaterThan(0));
    expect(moved.top, greaterThan(0));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
