import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

import 'desktop_window_test.dart' show openDesktopWindow, windowsByKey;
import 'network_panel_test.dart' show OverviewApi, openOverview;

void main() {
  final panel = find.byKey(const ValueKey('monitor-panel'));
  final search = find.byKey(const ValueKey('monitor-search'));
  final refresh = find.byKey(const ValueKey('monitor-refresh'));

  testWidgets('从 Dock 打开 Monitor，缩到最小窗口仍可直接刷新', (tester) async {
    await openDesktopWindow(tester);
    await tester.tap(find.byKey(const ValueKey('dock-overview')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final window = find.ancestor(of: panel, matching: windowsByKey());
    final key = tester.widget(window).key! as ValueKey<String>;
    final id = key.value.substring('desktop-window-'.length);
    final handle = find.byKey(ValueKey('resize-$id-1.0-1.0'));
    await tester.dragFrom(tester.getCenter(handle), const Offset(-720, -490));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getSize(window), const Size(420, 280));
    expect(tester.getSize(panel).width, lessThanOrEqualTo(420));
    expect(refresh.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Monitor 的资源占比与刷新在浅色和深色模式下均可用', (tester) async {
    final api = OverviewApi();
    await openOverview(tester, api);
    final home = tester.widget<DesktopHome>(find.byType(DesktopHome));
    int requests() =>
        api.calls.where((op) => op['op'] == 'serverstatus').length;

    for (final brightness in [Brightness.light, Brightness.dark]) {
      if (brightness == Brightness.dark) {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            themeAnimationDuration: Duration.zero,
            home: home,
          ),
        );
        await tester.pump();
      }
      expect(Theme.of(tester.element(search)).brightness, brightness);
      expect(
        find.descendant(of: panel, matching: find.text('50%')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: panel, matching: find.text('30%')),
        findsOneWidget,
      );
      final before = requests();
      await tester.tap(refresh);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(requests(), before + 1);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('按进程名、用户和 PID 筛选，缩放窗口和自动采样保留筛选与排序', (tester) async {
    await openOverview(tester, OverviewApi());
    double top(String name) => tester.getTopLeft(find.text(name)).dy;
    await tester.tap(find.text('发送'));
    await tester.pump();
    expect(top('sshd'), lessThan(top('nginx')));

    Future<void> filter(String query) async {
      await tester.enterText(search, query);
      await tester.pump();
    }

    await filter('NGIN');
    expect(find.text('nginx'), findsOneWidget);
    expect(find.text('sshd'), findsNothing);
    await filter('www');
    expect(find.text('nginx'), findsOneWidget);
    expect(find.text('sshd'), findsNothing);
    await filter('1000');
    expect(find.text('sshd'), findsOneWidget);
    expect(find.text('nginx'), findsNothing);

    final wide = tester.view.physicalSize;
    final panelWidth = tester.getSize(panel).width;
    for (final size in [Size(730, wide.height), wide]) {
      tester.view.physicalSize = size;
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(panel).width,
        size == wide ? panelWidth : lessThan(panelWidth),
      );
      expect(find.text('sshd'), findsOneWidget);
      expect(find.text('nginx'), findsNothing);
    }
    await filter('missing-process');
    expect(find.text('没有匹配项'), findsOneWidget);
    await tester.tap(find.byTooltip('清除搜索'));
    await tester.pump();
    expect(top('sshd'), lessThan(top('nginx')));
    expect(find.text('未归属连接'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
