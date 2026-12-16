part of 'main.dart';

const _calendarMonths = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];
const _weekdays = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

String _weekday(DateTime date, bool en) =>
    en ? _weekdays[date.weekday - 1] : '星期${'一二三四五六日'[date.weekday - 1]}';

const _calendarSize = Size(510, 566);
const _calendarKey = ValueKey('calendar-window');

Widget _calendarContent() => _LocalClock(
  dateOnly: true,
  builder: (today) => LunarCalendar(today: today),
);

class _CalendarDockIcon extends StatelessWidget {
  const _CalendarDockIcon();

  @override
  Widget build(BuildContext context) => _LocalClock(
    dateOnly: true,
    builder: (today) => Container(
      width: 46,
      height: 46,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(11),
        boxShadow: const [
          BoxShadow(color: Colors.black26, blurRadius: 3, offset: Offset(0, 2)),
        ],
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _english(context)
                  ? _weekdays[today.weekday - 1].substring(0, 3).toUpperCase()
                  : '周${'一二三四五六日'[today.weekday - 1]}',
              style: const TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                height: 1.2,
                color: Color(0xffe6332a),
              ),
            ),
            Text(
              '${today.day}',
              style: const TextStyle(
                fontSize: 27,
                height: 1,
                fontWeight: FontWeight.w400,
                color: Color(0xff161619),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// 侧栏模式没有桌面窗口管理器。让时钟持有浮窗，切换页面时保留日期，
/// 切换布局时随时钟一起移除。窗口以外的点击直接交给下面的页面。
class _SidebarCalendarClock extends StatefulWidget {
  const _SidebarCalendarClock();

  @override
  State<_SidebarCalendarClock> createState() => _SidebarCalendarClockState();
}

class _SidebarCalendarClockState extends State<_SidebarCalendarClock> {
  final portal = OverlayPortalController();
  final clockKey = GlobalKey();
  bool minimized = false, zoomed = false;

  @override
  Widget build(BuildContext context) => OverlayPortal(
    controller: portal,
    overlayChildBuilder: (context) => _WindowMinimize(
      minimized: minimized,
      target: clockKey,
      child: ExcludeFocus(
        excluding: minimized,
        child: _MovableFileFrame(
          large: zoomed,
          maxWidth: _calendarSize.width,
          maxHeight: _calendarSize.height,
          builder: (move, _) => _MacWindowFrame(
            key: _calendarKey,
            title: const _UiLabel('日历'),
            onClose: () {
              zoomed = false;
              portal.hide();
            },
            onMinimize: () => setState(() => minimized = true),
            zoomed: zoomed,
            onZoom: () => setState(() => zoomed = !zoomed),
            onMove: move,
            child: _calendarContent(),
          ),
        ),
      ),
    ),
    child: _MenuClock(
      key: clockKey,
      onTap: () {
        if (minimized) setState(() => minimized = false);
        portal.show();
      },
    ),
  );
}

/// Convert the local civil date, without shifting midnight through UTC.
class _CalendarDay {
  _CalendarDay(this.date) {
    final lunar = Solar.fromYmd(date.year, date.month, date.day).getLunar();
    final month = '${lunar.getMonthInChinese()}月';
    final day = lunar.getDayInChinese();
    lunarDate = '$month$day';
    lunarYear = '${lunar.getYearInGanZhi()}${lunar.getYearShengXiao()}年';
    final term = lunar.getJieQi();
    events = [...lunar.getFestivals(), if (term.isNotEmpty) term];
    caption = events.firstOrNull ?? (lunar.getDay() == 1 ? month : day);
  }

  final DateTime date;
  late final String lunarDate, lunarYear, caption;
  late final List<String> events;
}

/// Today's calendar page doubles as a launcher on the desktop.
class DesktopCalendarCard extends StatelessWidget {
  const DesktopCalendarCard({super.key, required this.today});
  static const size = Size(137, 146);
  final DateTime today;

  @override
  Widget build(BuildContext context) {
    final day = _CalendarDay(today);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final accent = dark ? const Color(0xffff967c) : const Color(0xffbb4835);
    final text = dark ? const Color(0xfffaf9f6) : const Color(0xff262a35);
    final sub = dark ? const Color(0xffceced5) : const Color(0xff555c6c);
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    return Tooltip(
      message: _ui(context, '打开日历'),
      child: Material(
        key: const ValueKey('desktop-calendar'),
        color: dark ? const Color(0xff2c2c30) : const Color(0xfff7f5f2),
        surfaceTintColor: Colors.transparent,
        elevation: 7,
        shadowColor: const Color(0x44333a4d),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: dark ? Colors.white12 : Colors.white70),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => context
              .findAncestorStateOfType<_DesktopWindowsState>()
              ?.open('calendar'),
          child: SizedBox.fromSize(
            size: size,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 12, 14),
              child: FittedBox(
                alignment: Alignment.topLeft,
                fit: BoxFit.scaleDown,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _calendarMonths[today.month - 1].toUpperCase(),
                      style: TextStyle(
                        fontFamily: mac ? '.SF UI Text' : null,
                        fontSize: 10,
                        height: 1.4,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1,
                        color: accent,
                      ),
                    ),
                    Text(
                      '${today.day}',
                      style: TextStyle(
                        fontFamily: mac ? '.SF UI Display' : null,
                        fontFeatures: const [
                          ui.FontFeature.proportionalFigures(),
                        ],
                        fontSize: 52,
                        height: 1.1,
                        fontWeight: FontWeight.w500,
                        letterSpacing: -2.4,
                        color: text,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _weekday(today, _english(context)),
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                        color: sub,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      day.lunarDate,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.3,
                        fontWeight: FontWeight.w500,
                        color: accent,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class LunarCalendar extends StatefulWidget {
  const LunarCalendar({super.key, required this.today});
  final DateTime today;

  @override
  State<LunarCalendar> createState() => _LunarCalendarState();
}

class _LunarCalendarState extends State<LunarCalendar> {
  late DateTime selected;
  DateTime? _month;

  // Reuse the visible six weeks while selecting a date, dragging or resizing.
  late List<_CalendarDay> days;

  @override
  void initState() {
    super.initState();
    _select(widget.today);
  }

  @override
  void didUpdateWidget(LunarCalendar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (DateUtils.isSameDay(selected, oldWidget.today)) _select(widget.today);
  }

  void _select(DateTime date) {
    final first = DateTime(date.year, date.month);
    if (!DateUtils.isSameMonth(_month, first)) {
      _month = first;
      days = List.generate(
        42,
        (i) => _CalendarDay(
          DateTime(first.year, first.month, 2 - first.weekday + i),
        ),
      );
    }
    selected = DateUtils.dateOnly(date);
  }

  void _changeMonth(int delta) {
    final month = DateTime(selected.year, selected.month + delta);
    final day = min(
      selected.day,
      DateUtils.getDaysInMonth(month.year, month.month),
    );
    setState(() => _select(DateTime(month.year, month.month, day)));
  }

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final primary = dark ? const Color(0xfff5f5f7) : const Color(0xff262a35);
    final second = dark ? const Color(0xffb8bac5) : const Color(0xff686d78);
    final red = dark ? const Color(0xffff9c86) : const Color(0xffb64030);
    final blue = dark ? const Color(0xff80b6ff) : const Color(0xff2868c0);
    final day = days.firstWhere((d) => d.date == selected);
    final month = _calendarMonths[selected.month - 1];
    final title = en
        ? '$month ${selected.year}'
        : '${selected.year}年${selected.month}月';
    final detail = en
        ? '${_weekday(selected, en)}, $month ${selected.day}'
        : '${selected.month}月${selected.day}日  ${_weekday(selected, en)}';

    Widget arrow(String label, IconData icon, int delta) {
      final year = DateTime(selected.year, selected.month + delta).year;
      return IconButton(
        tooltip: _ui(context, label),
        onPressed: year < 1901 || year > 2100
            ? null
            : () => _changeMonth(delta),
        icon: Icon(icon, size: 18),
        constraints: const BoxConstraints.tightFor(width: 30, height: 32),
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.standard,
        color: second,
      );
    }

    Widget cell(_CalendarDay item) {
      final date = item.date;
      if (date.year < 1901 || date.year > 2100) return const SizedBox.shrink();
      final active = selected == date;
      final today = DateUtils.isSameDay(date, widget.today);
      final outside = date.month != selected.month;
      final label = en
          ? '${_calendarMonths[date.month - 1]} ${date.day}, ${date.year}'
          : '${date.year}年${date.month}月${date.day}日';
      final faded = dark ? const Color(0xff8c8d97) : const Color(0xff969ba6);
      final foreground = active
          ? Colors.white
          : outside
          ? faded
          : date.weekday >= DateTime.saturday
          ? red
          : primary;
      final caption = active
          ? Colors.white
          : outside
          ? faded
          : item.events.isNotEmpty
          ? red
          : second;
      final shape = RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: today && !active ? BorderSide(color: blue) : BorderSide.none,
      );
      return Padding(
        padding: const EdgeInsets.all(2),
        child: Semantics(
          selected: active,
          button: true,
          label: [
            label,
            _weekday(date, en),
            item.lunarDate,
            ...item.events,
          ].join(' '),
          child: Material(
            color: active ? const Color(0xff3476cd) : Colors.transparent,
            shape: shape,
            child: InkWell(
              key: ValueKey(
                'calendar-day-${date.year}-${date.month}-${date.day}',
              ),
              customBorder: shape,
              onTap: () => setState(() => _select(date)),
              child: ExcludeSemantics(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 3,
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '${date.day}',
                          style: TextStyle(
                            fontSize: 16,
                            height: 1.2,
                            fontWeight: FontWeight.w600,
                            color: foreground,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          item.caption,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.2,
                            color: caption,
                            fontWeight: item.events.isEmpty
                                ? FontWeight.w400
                                : FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, c) {
        final compact = c.maxWidth < 430;
        final horizontal = compact ? 10.0 : 22.0;
        final rowHeight = ((c.maxHeight - 176) / 6).clamp(46.0, 76.0);
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: SingleChildScrollView(
              padding: EdgeInsets.symmetric(
                horizontal: horizontal,
                vertical: 18,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: FittedBox(
                          alignment: Alignment.centerLeft,
                          fit: BoxFit.scaleDown,
                          child: Text(
                            title,
                            style: TextStyle(
                              color: primary,
                              fontWeight: FontWeight.w700,
                              fontSize: 21,
                            ),
                          ),
                        ),
                      ),
                      if (!compact)
                        arrow('上一年', Icons.keyboard_double_arrow_left, -12),
                      arrow('上个月', Icons.chevron_left_rounded, -1),
                      TextButton(
                        onPressed: () => setState(() => _select(widget.today)),
                        style: TextButton.styleFrom(
                          foregroundColor: blue,
                          backgroundColor: blue.withValues(alpha: .09),
                          minimumSize: const Size(52, 32),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        child: _UiLabel('今天'),
                      ),
                      arrow('下个月', Icons.chevron_right_rounded, 1),
                      if (!compact)
                        arrow('下一年', Icons.keyboard_double_arrow_right, 12),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      for (var i = 0; i < 7; i++)
                        Expanded(
                          child: Center(
                            child: Text(
                              en ? _weekdays[i].substring(0, 3) : '一二三四五六日'[i],
                              style: TextStyle(
                                color: i >= 5 ? red : second,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  for (var row = 0; row < 6; row++)
                    SizedBox(
                      height: rowHeight,
                      child: Row(
                        children: [
                          for (var col = 0; col < 7; col++)
                            Expanded(child: cell(days[row * 7 + col])),
                        ],
                      ),
                    ),
                  const SizedBox(height: 10),
                  const Divider(height: 1),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              detail,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: primary,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '${en ? 'Lunar' : '农历'}  ${day.lunarYear}  ${day.lunarDate}',
                              style: TextStyle(fontSize: 13, color: second),
                            ),
                          ],
                        ),
                      ),
                      if (day.events.isNotEmpty)
                        Flexible(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Text(
                              day.events.join(' · '),
                              style: TextStyle(
                                color: red,
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
