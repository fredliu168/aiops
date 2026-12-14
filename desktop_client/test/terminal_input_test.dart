import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';
import 'package:xterm/xterm.dart';

void main() {
  testWidgets(
    'terminal copies selection and pastes with Ctrl Shift shortcuts',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      String? clipboard;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData')
            clipboard = (call.arguments as Map)['text'] as String;
          if (call.method == 'Clipboard.getData') return {'text': clipboard};
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final output = <String>[];
      final terminal = Terminal()..onOutput = output.add;
      await tester.pumpWidget(
        MaterialApp(home: TerminalSessionView(terminal: terminal)),
      );
      await tester.pump();
      terminal.write('nvidia-smi');
      final controller = tester
          .widget<TerminalView>(find.byType(TerminalView))
          .controller!;
      controller.setSelection(
        terminal.buffer.createAnchor(0, 0),
        terminal.buffer.createAnchor(10, 0),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(clipboard, 'nvidia-smi');
      expect(output, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(output.join(), 'nvidia-smi');
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'activating a background terminal accepts text on the first click',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var active = false;
      final output = <String>[];
      final terminal = Terminal()..onOutput = output.add;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              return Listener(
                onPointerDown: (_) => setState(() => active = true),
                child: ExcludeFocus(
                  excluding: !active,
                  child: TerminalSessionView(terminal: terminal),
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();
      expect(tester.testTextInput.hasAnyClients, isFalse);
      await tester.tap(find.byType(TerminalView));
      await tester.pump();
      expect(tester.testTextInput.hasAnyClients, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE, character: 'e');
      await tester.sendKeyEvent(LogicalKeyboardKey.space, character: ' ');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'A');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab, character: '\t');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(output.join(), 'e A\t\r');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Windows terminal supports committed IME text and control keys', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final output = <String>[];
    final terminal = Terminal()..onOutput = output.add;
    await tester.pumpWidget(
      MaterialApp(home: TerminalSessionView(terminal: terminal)),
    );
    await tester.pump();
    tester.testTextInput.enterText('ls');
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'zhong',
        selection: TextSelection.collapsed(offset: 5),
        composing: TextRange(start: 0, end: 5),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyG, character: 'g');
    expect(output.join(), 'ls');
    tester.testTextInput.enterText('中文');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(output.join(), 'ls中文\r\x03');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
