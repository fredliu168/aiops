import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  Future<int Function()> pumpWindow(WidgetTester tester) async {
    var toggles = 0;
    var large = false;
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setLocal) {
              return Center(
                child: SizedBox(
                  width: 900,
                  height: 600,
                  child: MacFileWindow(
                    title: 'note.txt',
                    large: large,
                    dark: false,
                    onToggleLarge: () => setLocal(() {
                      large = !large;
                      toggles++;
                    }),
                    onToggleDark: () {},
                    onClose: () {},
                    child: const Center(child: Text('内容')),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return () => toggles;
  }

  testWidgets('双击标题栏切换最大化', (tester) async {
    final toggles = await pumpWindow(tester);
    final title = find.byKey(const ValueKey('file-window-title'));
    expect(title, findsOneWidget);

    // 双击标题栏中间（用户最常点的位置）。
    final center = tester.getCenter(title);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 350));
    expect(toggles(), isNot(0), reason: '双击标题栏应切换最大化');
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
