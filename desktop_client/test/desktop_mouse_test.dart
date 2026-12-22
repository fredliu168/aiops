import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Mac 远控按 AppKit 的按下和抬起计数识别双击与拖动', () async {
    final root = await Directory.systemTemp.createTemp('desktop-mouse-');
    addTearDown(() => root.delete(recursive: true));
    final source = await File('../src/mac_desktop_helper.swift').readAsString();
    final swift = File('${root.path}/probe.swift');
    // Use the production input handler without starting capture or posting
    // any events to the user's desktop.
    await swift.writeAsString('''
${source.substring(0, source.indexOf('// MARK: - Entry point'))}
var counts: [Int] = []
let handler = InputHandler(
    bounds: CGRect(x: 0, y: 0, width: 1000, height: 500),
    doubleClickInterval: 0.4
) { event in
    switch event.type {
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
         .otherMouseDown, .otherMouseUp:
        counts.append(NSEvent(cgEvent: event)!.clickCount)
    default: break
    }
}
func point(_ time: Double, _ mask: Int, _ x: Double = 0.5) {
    handler.pointer(x: x, y: 0.5, buttons: mask, at: time)
}
func click(_ time: Double, _ mask: Int = 1, _ x: Double = 0.5) {
    point(time, mask, x)
    point(time + 0.03, 0, x)
}
func check(_ expected: [Int]) {
    precondition(counts == expected, String(describing: counts))
    counts.removeAll()
}
click(0)
point(0.1, 0, 0.501)
click(0.2, 1, 0.502)
click(0.35)
check([1, 1, 2, 2, 3, 3])
click(1)
click(1.45)
click(1.55, 1, 0.52)
check([1, 1, 1, 1, 1, 1])
click(2)
click(2.1, 2)
click(2.2, 2)
click(2.3, 4)
click(2.4, 4)
check([1, 1, 1, 1, 2, 2, 1, 1, 2, 2])
point(3, 1)
point(3.1, 1, 0.6)
point(3.2, 0)
click(3.3)
check([1, 1, 1, 1])
handler.scroll(x: 0.5, y: 0.5, dx: 0, dy: 2)
click(3.4)
handler.key(code: 0, down: true, newFlags: 0)
click(3.5)
check([1, 1, 1, 1])
''');
    final result = await Process.run('xcrun', ['swift', swift.path]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }, skip: !Platform.isMacOS);
}
