part of 'main.dart';

/// xlsx 表格的查看 / 编辑窗口。
///
/// 只重写改动过的单元格，保存时把其余内容原样写回，所以样式、列宽、合并单元格
/// 都不会丢（见 `excel_file.dart`）。
class ExcelEditorWindow extends StatefulWidget {
  const ExcelEditorWindow({
    super.key,
    required this.name,
    required this.path,
    required this.bytes,
    required this.onSave,
    this.onClose,
  });

  final String name;
  final String path;
  final Uint8List bytes;

  /// 保存回调：参数是重新打包后的 xlsx 字节。
  final Future<void> Function(Uint8List bytes) onSave;

  /// 关闭窗口。浮层窗口不是路由，必须由外部移除（缺省时退回 Navigator.pop，
  /// 只在作为独立页面/对话框使用时才安全）。
  final VoidCallback? onClose;

  @override
  State<ExcelEditorWindow> createState() => _ExcelEditorWindowState();
}

class _ExcelEditorWindowState extends State<ExcelEditorWindow> {
  static const _rowHeight = 28.0;
  static const _cellWidth = 116.0;
  static const _gutterWidth = 52.0;

  ExcelWorkbook? book;
  String? error;
  bool large = false, dark = false, saving = false;
  int sheetIndex = 0;
  int row = 1, column = 1;
  late final TextEditingController input = TextEditingController();
  final FocusNode inputFocus = FocusNode(debugLabel: 'excel-cell');

  bool get _mac => Platform.isMacOS;
  ExcelSheet? get sheet => book == null || book!.sheets.length <= sheetIndex
      ? null
      : book!.sheets[sheetIndex];
  bool get dirty => book?.dirty ?? false;

  @override
  void initState() {
    super.initState();
    try {
      book = ExcelWorkbook.parse(widget.bytes);
    } on FormatException catch (e) {
      error = e.message;
    } catch (e) {
      error = '$e';
    }
    _syncInput();
  }

  @override
  void dispose() {
    input.dispose();
    inputFocus.dispose();
    super.dispose();
  }

  void _syncInput() {
    input.text = sheet?.valueAt(row, column) ?? '';
    input.selection = TextSelection.collapsed(offset: input.text.length);
  }

  void _select(int nextRow, int nextColumn) {
    setState(() {
      row = nextRow.clamp(1, 100000);
      column = nextColumn.clamp(1, 16384);
      _syncInput();
    });
  }

  /// 把输入框里的文本写进当前单元格。
  void _commit({bool moveDown = false}) {
    final current = sheet;
    if (current == null) return;
    setState(() {
      current.setValue(row, column, input.text);
      if (moveDown) {
        row += 1;
        _syncInput();
      }
    });
  }

  Future<void> save() async {
    final workbook = book;
    if (workbook == null || saving) return;
    _commit();
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final bytes = workbook.build();
      await widget.onSave(bytes);
      if (!mounted) return;
      // 重新解析刚写出的字节：脏标记清零，原始 XML 也刷新。
      setState(() {
        book = ExcelWorkbook.parse(bytes);
        saving = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        saving = false;
        error = e.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  Future<void> close() async {
    if (saving) return;
    if (dirty) {
      final leave = await showMacDialog<bool>(
        context: context,
        builder: (ctx) => MacDialog(
          title: const _UiLabel('放弃未保存的修改？'),
          content: Text(widget.name),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const _UiLabel('继续编辑'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const _UiLabel('放弃修改'),
            ),
          ],
        ),
      );
      if (leave != true || !mounted) return;
    }
    if (!mounted) return;
    final close = widget.onClose;
    if (close != null) {
      close();
    } else {
      Navigator.pop(context, true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = sheet;
    final rows = current == null
        ? 0
        : (current.maxRow < 30 ? 30 : current.maxRow);
    final columns = current == null
        ? 0
        : (current.maxColumn < 6 ? 6 : current.maxColumn);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, meta: true): save,
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): save,
      },
      child: MacFileWindow(
        title: widget.name,
        modified: dirty,
        path: widget.path,
        large: large,
        dark: dark,
        maxWidth: 1100,
        maxHeight: 700,
        error: error,
        hint: _mac ? '⌘S 保存 · 回车写回单元格 · Esc 关闭' : 'Ctrl+S 保存 · 回车写回单元格',
        status: dirty ? '未保存' : null,
        statusColor: dark ? const Color(0xFFE0A44A) : const Color(0xFFB06A00),
        onToggleLarge: () => setState(() => large = !large),
        onToggleDark: () => setState(() => dark = !dark),
        onClose: close,
        onSave: save,
        actions: [
          FilledButton.icon(
            onPressed: saving ? null : save,
            icon: saving
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined, size: 16),
            label: const _UiLabel('保存'),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 34),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              textStyle: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
        child: current == null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    error == null
                        ? '这个文件里没有可显示的工作表'
                        : '无法作为表格打开：$error\n\n可以下载后用 Excel 打开。',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: muted),
                  ),
                ),
              )
            : Column(
                children: [
                  if (book!.sheets.length > 1) _sheetTabs(),
                  _formulaBar(),
                  const Divider(height: 1),
                  Expanded(child: _grid(current, rows, columns)),
                  _statusBar(current),
                ],
              ),
      ),
    );
  }

  Widget _sheetTabs() => Container(
    height: 34,
    alignment: Alignment.centerLeft,
    color: dark ? const Color(0xFF1E2023) : const Color(0xFFF7F8FA),
    padding: const EdgeInsets.symmetric(horizontal: 8),
    child: ListView(
      scrollDirection: Axis.horizontal,
      children: [
        for (var i = 0; i < book!.sheets.length; i++)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: TextButton(
              onPressed: () => setState(() {
                sheetIndex = i;
                row = 1;
                column = 1;
                _syncInput();
              }),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 28),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                backgroundColor: i == sheetIndex
                    ? (dark ? const Color(0xFF2C2F34) : Colors.white)
                    : null,
                foregroundColor: i == sheetIndex
                    ? brandBlue
                    : (dark ? const Color(0xFFBFC4CC) : muted),
                visualDensity: VisualDensity.compact,
              ),
              child: Text(book!.sheets[i].name),
            ),
          ),
      ],
    ),
  );

  Widget _formulaBar() => Container(
    height: 40,
    padding: const EdgeInsets.symmetric(horizontal: 10),
    color: dark ? const Color(0xFF24262B) : Colors.white,
    child: Row(
      children: [
        SizedBox(
          width: 68,
          child: Text(
            cellRef(row, column),
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: dark ? const Color(0xFFE8EAED) : ink,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: SizedBox(
            height: 28,
            child: TextField(
              key: const ValueKey('excel-cell-input'),
              controller: input,
              focusNode: inputFocus,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 6,
                ),
                hintText: '单元格内容',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(5),
                ),
              ),
              onChanged: (_) => _commit(),
              onSubmitted: (_) => _commit(moveDown: true),
            ),
          ),
        ),
      ],
    ),
  );

  Widget _grid(ExcelSheet current, int rows, int columns) {
    final line = dark ? const Color(0xFF2C2F34) : const Color(0xFFE9EDF3);
    final textStyle = TextStyle(
      fontSize: 12.5,
      color: dark ? const Color(0xFFE8EAED) : ink,
    );
    Widget cell(int r, int c) {
      final selected = r == row && c == column;
      return SizedBox(
        width: _cellWidth,
        height: _rowHeight,
        child: InkWell(
          onTap: () {
            _commit();
            _select(r, c);
            inputFocus.requestFocus();
          },
          child: Container(
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: selected
                  ? (dark ? const Color(0xFF2C3550) : const Color(0xFFEAF0FF))
                  : null,
              border: Border(
                right: BorderSide(color: line),
                bottom: BorderSide(color: line),
              ),
            ),
            child: Text(
              current.valueAt(r, c),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textStyle,
            ),
          ),
        ),
      );
    }

    return Scrollbar(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(
          width: _gutterWidth + columns * _cellWidth,
          child: Column(
            children: [
              // 列标题 A B C …
              SizedBox(
                height: _rowHeight,
                child: Row(
                  children: [
                    const SizedBox(width: _gutterWidth),
                    for (var c = 1; c <= columns; c++)
                      Container(
                        width: _cellWidth,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: dark
                              ? const Color(0xFF24262B)
                              : const Color(0xFFF4F7FD),
                          border: Border(right: BorderSide(color: line)),
                        ),
                        child: Text(
                          columnName(c),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: muted,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.builder(
                  itemExtent: _rowHeight,
                  itemCount: rows,
                  itemBuilder: (context, index) {
                    final r = index + 1;
                    return Row(
                      children: [
                        Container(
                          width: _gutterWidth,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: dark
                                ? const Color(0xFF24262B)
                                : const Color(0xFFF4F7FD),
                            border: Border(
                              right: BorderSide(color: line),
                              bottom: BorderSide(color: line),
                            ),
                          ),
                          child: Text(
                            '$r',
                            style: TextStyle(fontSize: 11, color: muted),
                          ),
                        ),
                        for (var c = 1; c <= columns; c++) cell(r, c),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _statusBar(ExcelSheet current) => Container(
    height: 24,
    padding: const EdgeInsets.symmetric(horizontal: 12),
    color: dark ? const Color(0xFF202226) : const Color(0xFFF7F8FA),
    alignment: Alignment.centerLeft,
    child: Text(
      '${current.name} · 第 $row 行 第 ${columnName(column)} 列 · '
      '${current.maxRow} 行 × ${current.maxColumn} 列',
      style: TextStyle(
        fontSize: 11,
        color: dark ? const Color(0xFF8A9099) : const Color(0xFF8993A7),
      ),
    ),
  );
}
