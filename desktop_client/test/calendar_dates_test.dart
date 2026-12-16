import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xingxun_desktop/main.dart';

Future<void> showMonth(WidgetTester tester, DateTime today) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Material(
        child: Center(
          child: SizedBox(
            width: 510,
            height: 522,
            child: LunarCalendar(today: today),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder day(String date) => find.byKey(ValueKey('calendar-day-$date'));

Future<void> tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  // Reference dates from the Hong Kong Observatory Gregorian-Lunar calendar.
  testWidgets('日期卡按本机公历日期显示星期和完整农历', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: DesktopCalendarCard(today: DateTime(2026, 12, 16, 23, 59)),
        ),
      ),
    );
    expect(find.text('DECEMBER'), findsOneWidget);
    expect(find.text('16'), findsOneWidget);
    expect(find.text('星期三'), findsOneWidget);
    expect(find.text('冬月初八'), findsOneWidget);
  });

  testWidgets('除夕、春节与节气标注不覆盖选中日期的农历信息', (tester) async {
    await showMonth(tester, DateTime(2026, 2, 16));
    expect(find.textContaining('腊月廿九'), findsOneWidget);
    expect(
      find.descendant(of: day('2026-2-16'), matching: find.text('除夕')),
      findsOneWidget,
    );
    await tap(tester, day('2026-2-17'));
    expect(find.textContaining('丙午马年  正月初一'), findsOneWidget);
    expect(
      find.descendant(of: day('2026-2-17'), matching: find.text('春节')),
      findsOneWidget,
    );
    await tap(tester, day('2026-2-4'));
    expect(
      find.descendant(of: day('2026-2-4'), matching: find.text('立春')),
      findsOneWidget,
    );
    // Selecting a spillover date moves to the next month.
    await tap(tester, day('2026-3-1'));
    expect(find.text('2026年3月'), findsOneWidget);
    await tap(tester, find.text('今天'));
    expect(find.text('2026年2月'), findsOneWidget);
    expect(find.textContaining('腊月廿九'), findsOneWidget);
  });

  testWidgets('闰月初一显示闰月名，跨年翻月并保留指定日期', (tester) async {
    await showMonth(tester, DateTime(2025, 7, 25));
    expect(find.textContaining('闰六月初一'), findsOneWidget);
    expect(
      find.descendant(of: day('2025-7-25'), matching: find.text('闰六月')),
      findsOneWidget,
    );
    await tap(tester, find.byTooltip('下一年'));
    expect(find.text('2026年7月'), findsOneWidget);
    await tap(tester, find.byTooltip('上一年'));
    expect(find.textContaining('闰六月初一'), findsOneWidget);
  });

  testWidgets('闰年月底切换到短月时选择该月最后一天', (tester) async {
    await showMonth(tester, DateTime(2024, 1, 31));
    await tap(tester, find.byTooltip('下个月'));
    expect(find.textContaining('2月29日'), findsOneWidget);
    await tap(tester, find.byTooltip('下一年'));
    expect(find.textContaining('2月28日'), findsOneWidget);
    await tap(tester, find.byTooltip('上个月'));
    expect(find.text('2025年1月'), findsOneWidget);
  });

  testWidgets('跨日跟随今天，正在浏览其他日期时保持选择', (tester) async {
    await showMonth(tester, DateTime(2026, 12, 31));
    await showMonth(tester, DateTime(2027, 1, 1));
    expect(find.text('2027年1月'), findsOneWidget);
    await tap(tester, day('2027-1-6'));
    await showMonth(tester, DateTime(2027, 1, 2));
    expect(find.textContaining('1月6日'), findsOneWidget);
    await tap(tester, find.text('今天'));
    expect(find.textContaining('1月2日'), findsOneWidget);
  });
}
