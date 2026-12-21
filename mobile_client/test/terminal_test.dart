import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_mobile/api.dart';
import 'package:xingxun_mobile/main.dart';
import 'package:xterm/xterm.dart' as xt;

class FakeSession implements TerminalSession {
  final done = Completer<int?>();
  final keys = <String>[];
  final sizes = <(int, int)>[];
  late VoidCallback ready;
  late ValueChanged<String> write;
  bool closed = false;

  @override
  Future<int?> run({
    required int columns,
    required int rows,
    required VoidCallback onConnected,
    required ValueChanged<String> onOutput,
  }) {
    sizes.add((columns, rows));
    ready = onConnected;
    write = onOutput;
    return done.future;
  }

  @override
  void input(String data) => keys.add(data);
  @override
  void resize(int columns, int rows) => sizes.add((columns, rows));
  @override
  void close() {
    closed = true;
    if (!done.isCompleted) done.complete();
  }
}

void main() {
  Future<void> show(WidgetTester t, List<FakeSession> sessions) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 740);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: TerminalPage(
          address: 'demo.example.org',
          createSession: () {
            final s = FakeSession();
            sessions.add(s);
            return s;
          },
        ),
      ),
    );
    await t.pump();
  }

  testWidgets('小屏终端输入、快捷键、窗口变化、断开与重连', (t) async {
    final sessions = <FakeSession>[];
    await show(t, sessions);
    final first = sessions.single;
    expect(find.text('取消连接'), findsOneWidget);
    first.ready();
    first.write('\x1b[32mhello\x1b[0m\r\n');
    await t.pumpAndSettle();
    expect(find.text('已连接'), findsOneWidget);
    xt.Terminal term() =>
        t.widget<xt.TerminalView>(find.byType(xt.TerminalView)).terminal;
    expect(term().buffer.getText(), contains('hello'));
    final before = first.sizes.last;
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pumpAndSettle();
    expect(first.sizes.last.$2, lessThan(before.$2));
    expect(first.sizes.last.$1, greaterThan(0));
    expect(t.testTextInput.hasAnyClients, isTrue);
    t.testTextInput.enterText('  pwd');
    await t.pump();
    for (final key in ['Ctrl+C', 'Tab', 'Esc', '↑']) {
      await t.tap(find.text(key));
      await t.pump();
    }
    expect(first.keys, ['pwd', '\x03', '\t', '\x1b', '\x1b[A']);
    await t.tap(find.text('断开'));
    await t.pumpAndSettle();
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(first.closed, isFalse);
    await t.tap(find.text('断开'));
    await t.pumpAndSettle();
    await t.tap(find.text('确认断开'));
    await t.pumpAndSettle();
    expect(first.closed, isTrue);
    await t.tap(find.text('重新连接'));
    await t.pump();
    final second = sessions.last;
    expect(second, isNot(same(first)));
    first.write('stale');
    second.ready();
    await t.pumpAndSettle();
    expect(term().buffer.getText(), isNot(contains('stale')));
    second.done.complete(0);
    await t.pumpAndSettle();
    expect(find.text('已退出 · 退出码 0'), findsOneWidget);
    expect(second.closed, isTrue);
  });

  testWidgets('握手可取消，重连失败后允许重试，退出页面关闭会话', (t) async {
    final sessions = <FakeSession>[];
    await show(t, sessions);
    await t.tap(find.text('取消连接'));
    await t.pumpAndSettle();
    expect(sessions.single.closed, isTrue);
    await t.tap(find.text('重新连接'));
    await t.pump();
    sessions.last.done.completeError(StateError('握手失败'));
    await t.pumpAndSettle();
    expect(find.text('连接失败'), findsOneWidget);
    await t.tap(find.text('重新连接'));
    await t.pump();
    sessions.last.ready();
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox());
    expect(sessions.last.closed, isTrue);
  });
}
