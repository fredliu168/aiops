part of 'main.dart';

const _heifExtensions = {'heic', 'heif'};

/// 内置图片窗口使用 Flutter 解码器，HEIC / HEIF 由系统图像解码器处理。
const imageFileExtensions = {
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'wbmp',
  ..._heifExtensions,
};

/// 已知的二进制后缀：这些文件不进代码编辑器，改走图片窗口或原生预览。
const binaryFileExtensions = {
  ...imageFileExtensions,
  'ico',
  'tif',
  'tiff',
  'psd',
  'avif',
  'mp4',
  'mov',
  'mkv',
  'avi',
  'webm',
  'flv',
  'wmv',
  'm4v',
  'mpg',
  'mpeg',
  'mp3',
  'wav',
  'flac',
  'aac',
  'ogg',
  'm4a',
  'wma',
  'aiff',
  'ape',
  'zip',
  'tar',
  'gz',
  'tgz',
  'bz2',
  'xz',
  '7z',
  'rar',
  'zst',
  'lz4',
  'jar',
  'war',
  'deb',
  'rpm',
  'apk',
  'ipa',
  'dmg',
  'iso',
  'img',
  'pdf',
  'doc',
  'docx',
  'docm',
  'xls',
  'xlsx',
  'xlsm',
  'ppt',
  'pptx',
  'odt',
  'ods',
  'odp',
  'exe',
  'dll',
  'so',
  'dylib',
  'bin',
  'class',
  'pyc',
  'o',
  'a',
  'lib',
  'wasm',
  'node',
  'ttf',
  'otf',
  'woff',
  'woff2',
  'eot',
  'db',
  'sqlite',
  'sqlite3',
  'mdb',
  'parquet',
  'orc',
  'avro',
};

String? _decodeFileText(Uint8List data) {
  if (data.take(8192).contains(0)) return null;
  try {
    final text = utf8.decode(data);
    return text.startsWith('\uFEFF') ? text.substring(1) : text;
  } on FormatException {
    return null;
  }
}

/// 按文件名挑选语法高亮规则，未知类型按纯文本处理。
Mode codeModeFor(String name) {
  final base = name.split('/').last.toLowerCase();
  final dot = base.lastIndexOf('.');
  // 没有扩展名时用整个文件名比较，这样 Dockerfile / Makefile 也能识别。
  final ext = switch (base) {
    '.bashrc' ||
    '.bash_profile' ||
    '.zshrc' ||
    '.zprofile' ||
    '.profile' => 'sh',
    '.env' || '.gitconfig' || '.editorconfig' => 'ini',
    _ when base.startsWith('dockerfile.') => 'dockerfile',
    _ when base.startsWith('.env.') => 'ini',
    _ => dot > 0 ? base.substring(dot + 1) : base,
  };
  final key = switch (ext) {
    'sql' => 'sql',
    'py' || 'pyw' || 'pyi' => 'python',
    'js' || 'mjs' || 'cjs' || 'jsx' => 'javascript',
    'ts' || 'tsx' || 'mts' || 'cts' => 'typescript',
    'json' || 'jsonc' || 'ipynb' => 'json',
    'sh' || 'bash' || 'zsh' || 'ksh' || 'fish' || 'profile' => 'bash',
    'dart' => 'dart',
    'yml' || 'yaml' => 'yaml',
    'xml' ||
    'html' ||
    'htm' ||
    'xhtml' ||
    'svg' ||
    'plist' ||
    'vue' ||
    'svelte' => 'xml',
    'c' || 'h' => 'c',
    'cc' || 'cpp' || 'cxx' || 'hpp' || 'hh' || 'hxx' || 'ino' => 'cpp',
    'rs' => 'rust',
    'go' => 'go',
    'java' => 'java',
    'kt' || 'kts' => 'kotlin',
    'rb' || 'gemspec' || 'rake' => 'ruby',
    'php' => 'php',
    'cs' => 'csharp',
    'swift' => 'swift',
    'css' => 'css',
    'scss' => 'scss',
    'less' => 'less',
    'md' || 'markdown' => 'markdown',
    'ini' ||
    'conf' ||
    'cfg' ||
    'toml' ||
    'properties' ||
    'env' ||
    'service' ||
    'desktop' => 'ini',
    'diff' || 'patch' => 'diff',
    'lua' => 'lua',
    'pl' || 'pm' => 'perl',
    'r' => 'r',
    'scala' => 'scala',
    'tex' || 'latex' || 'sty' => 'latex',
    'ps1' || 'psm1' => 'powershell',
    'bat' || 'cmd' => 'dos',
    'proto' => 'protobuf',
    'gql' || 'graphql' => 'graphql',
    'groovy' || 'gradle' => 'groovy',
    'mk' || 'makefile' || 'gnumakefile' => 'makefile',
    'dockerfile' => 'dockerfile',
    _ => 'plaintext',
  };
  return builtinAllLanguages[key] ?? builtinAllLanguages['plaintext']!;
}

/// 窗口级快捷键：⌘/Ctrl+S 保存、Esc 关闭。
///
/// 不用 CallbackShortcuts：对话框打开后只要点到窗口里的非焦点区域，焦点就会落到
/// ModalScope 上，基于焦点的绑定那时收不到按键（表现就是快捷键失灵）。
/// 这里直接注册 HardwareKeyboard 全局处理器，并且只在自己这层路由位于最上层时生效。
class _WindowKeys extends StatefulWidget {
  const _WindowKeys({required this.child, required this.onClose, this.onSave});

  final Widget child;
  final VoidCallback onClose;
  final Future<void> Function()? onSave;

  @override
  State<_WindowKeys> createState() => _WindowKeysState();
}

class _WindowKeysState extends State<_WindowKeys> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool get _topmost {
    if (!mounted) return false;
    final floating = context
        .dependOnInheritedWidgetOfExactType<_FloatingEditorScope>();
    if (floating != null && (!floating.active || _editorsHidden.value)) {
      return false;
    }
    final route = ModalRoute.of(context);
    return route == null || route.isCurrent;
  }

  bool _onKey(KeyEvent event) {
    if (event is KeyUpEvent || !_topmost) return false;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      widget.onClose();
      return true;
    }
    if (key != LogicalKeyboardKey.keyS) return false;
    final keyboard = HardwareKeyboard.instance;
    if (!keyboard.isMetaPressed && !keyboard.isControlPressed) return false;
    final save = widget.onSave;
    if (save == null) return false;
    unawaited(save());
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 文件窗口沿用桌面窗框，保留独立配色、文件状态与编辑操作。
class MacFileWindow extends StatelessWidget {
  const MacFileWindow({
    super.key,
    required this.title,
    required this.child,
    required this.large,
    required this.dark,
    required this.onToggleLarge,
    required this.onClose,
    required this.onToggleDark,
    this.onSave,
    this.onEscape,
    this.path,
    this.status,
    this.statusColor,
    this.error,
    this.actions = const <Widget>[],
    this.hint,
    this.background,
    this.maxWidth = 960,
    this.maxHeight = 640,
    this.borderOnForeground = true,
    this.modified = false,
  });

  final String title;
  final Widget child;
  final bool large;
  final bool dark;
  final VoidCallback onToggleLarge;
  final VoidCallback onClose;
  final VoidCallback onToggleDark;
  final VoidCallback? onEscape;

  /// 保存回调；提供后 ⌘/Ctrl+S 触发保存。
  final Future<void> Function()? onSave;
  final String? path;
  final String? status;
  final Color? statusColor;
  final String? error;
  final List<Widget> actions;
  final String? hint;
  final Color? background;
  final double maxWidth, maxHeight;

  /// 有未保存修改时在标题后显示星号。
  final bool borderOnForeground;
  final bool modified;

  static const _darkLine = Color(0xFF34373D);
  static const _darkFoot = Color(0xFF1E2023);
  static const _lightLine = Color(0xFFE1E6EF);
  static const _lightFoot = Color(0xFFFAFBFC);

  @override
  Widget build(BuildContext context) {
    final floating = context
        .dependOnInheritedWidgetOfExactType<_FloatingEditorScope>();
    // The Dock uses the red button's close path, including dirty-file
    // confirmation. Escape can have different semantics in an image gallery.
    if (floating != null) {
      floating.dock.requestClose = () {
        if (modified) floating.dock.restore();
        onClose();
      };
    }
    return _WindowKeys(
      onClose: onEscape ?? onClose,
      onSave: onSave,
      child: _MovableFileFrame(
        large: large,
        onRestore: onToggleLarge,
        maxWidth: maxWidth,
        maxHeight: maxHeight,
        builder: (move, width) {
          final statusLabel = status == null || statusColor == null
              ? null
              : Text(
                  status!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: statusColor,
                  ),
                );
          // 窄窗口将编辑操作放在单独一行，标题和未保存标记仍然居中。
          final compact = width < 600;
          return _MacWindowFrame(
            key: const ValueKey('file-window-frame'),
            borderOnForeground: borderOnForeground,
            titleKey: const ValueKey('file-window-title'),
            titleInset: compact
                ? 80
                : actions.length > 2
                ? 236
                : 156,
            title: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (modified)
                  Text(
                    ' *',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: dark
                          ? const Color(0xFFE0A44A)
                          : const Color(0xFFB06A00),
                    ),
                  ),
              ],
            ),
            dark: dark,
            background: background,
            active: floating?.active ?? true,
            zoomed: large,
            restoreLabel: '还原',
            onClose: onClose,
            onMinimize: floating?.minimize,
            onZoom: onToggleLarge,
            onMove: move,
            leadingAccessory: compact || statusLabel == null
                ? null
                : Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 68),
                      child: statusLabel,
                    ),
                  ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!compact) ...actions,
                IconButton(
                  onPressed: onToggleDark,
                  tooltip: dark ? '切换明亮模式' : '切换暗色模式',
                  iconSize: 18,
                  visualDensity: VisualDensity.compact,
                  color: dark ? const Color(0xFFBFC4CC) : muted,
                  icon: Icon(
                    dark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
                  ),
                ),
              ],
            ),
            child: Column(
              children: [
                if (compact && (actions.isNotEmpty || statusLabel != null))
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 3,
                    ),
                    child: Row(
                      children: [
                        Expanded(child: statusLabel ?? const SizedBox.shrink()),
                        ...actions,
                      ],
                    ),
                  ),
                if (error != null) _errorBar(),
                Expanded(child: child),
                _footer(),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _errorBar() => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
    color: dark ? const Color(0xFF4A2223) : const Color(0xFFFDECEA),
    child: Text(
      error!,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12,
        color: dark ? const Color(0xFFFFB4AB) : const Color(0xFFB3261E),
      ),
    ),
  );

  Widget _footer() => Container(
    height: 26,
    padding: const EdgeInsets.symmetric(horizontal: 14),
    decoration: BoxDecoration(
      color: dark ? _darkFoot : _lightFoot,
      border: Border(top: BorderSide(color: dark ? _darkLine : _lightLine)),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            path ?? '',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              color: dark ? const Color(0xFF8A9099) : const Color(0xFF8993A7),
            ),
          ),
        ),
        Text(
          hint ?? 'Esc 关闭',
          style: TextStyle(
            fontSize: 11,
            color: dark ? const Color(0xFF8A9099) : const Color(0xFF8993A7),
          ),
        ),
      ],
    ),
  );
}

/// 代码编辑窗口：默认明亮模式，正文是带语法高亮的可编辑区，
/// ⌘S（Windows / Linux 为 Ctrl+S）保存，Esc 关闭。
class FileCodeEditorWindow extends StatefulWidget {
  const FileCodeEditorWindow({
    super.key,
    required this.name,
    required this.path,
    required this.initialText,
    required this.onSave,
    this.append = false,
    this.allowAppend = false,
    this.closeOnSave = false,
    this.initialDark = false,
    this.mode,
    this.header,
  });

  final String name;
  final String path;
  final String initialText;

  /// 保存回调；append 为 true 表示把内容追加到原文件末尾。
  /// 只读预览传 null，不注册保存快捷键。
  final Future<void> Function(String text, bool append)? onSave;

  /// 打开时即为追加模式；追加是一次性操作，保存成功后关闭窗口。
  final bool append;

  /// 允许在编辑过程中切换为追加模式。
  final bool allowAppend;

  /// 保存成功后关闭窗口，用于新建 / 配置编辑这类一次完成的流程。
  final bool closeOnSave;
  final bool initialDark;

  /// 覆盖按文件名推断的语法高亮规则。
  final Mode? mode;

  /// 编辑器上方的附加表单，例如新建配置时的文件名输入。
  final Widget? header;

  @override
  State<FileCodeEditorWindow> createState() => _FileCodeEditorWindowState();
}

class _FileCodeEditorWindowState extends State<FileCodeEditorWindow> {
  late final CodeLineEditingController controller;
  late final Mode mode;
  late String saved;
  late bool append;
  late bool dark = widget.initialDark;
  bool large = false, saving = false, dirty = false;
  String? error;
  bool hasSaved = false;
  bool get readOnly => widget.onSave == null;
  int zoom = 100;
  void setZoom(int value) => setState(() => zoom = value.clamp(50, 300));

  bool get _mac => Platform.isMacOS;

  @override
  void initState() {
    super.initState();
    controller = CodeLineEditingController.fromText(widget.initialText);
    mode = widget.mode ?? codeModeFor(widget.name);
    saved = widget.initialText;
    append = widget.append;
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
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
    if (mounted) finish(hasSaved);
  }

  void finish(bool saved) {
    final floating = context
        .dependOnInheritedWidgetOfExactType<_FloatingEditorScope>();
    if (floating != null) {
      floating.close(saved);
    } else {
      Navigator.pop(context, saved);
    }
  }

  Future<void> save({bool shortcut = false}) async {
    final write = widget.onSave;
    if (saving || write == null) return;
    setState(() {
      saving = true;
      error = null;
    });
    final text = controller.text;
    try {
      await write(text, append);
      if (!mounted) return;
      hasSaved = true;
      if (!shortcut && (append || widget.closeOnSave)) {
        finish(true);
        return;
      }
      setState(() {
        saving = false;
        if (append) controller.text = '';
        saved = append ? '' : text;
        dirty = controller.text != saved;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        saving = false;
        error = e.toString().replaceFirst('Bad state: ', '');
      });
    }
  }

  /// 切换为追加模式：清空编辑区，保存时把新增内容追加到原文件末尾。
  Future<void> switchToAppend() async {
    if (saving || append) return;
    final ok = await showMacDialog<bool>(
      context: context,
      builder: (ctx) => MacDialog(
        title: const _UiLabel('切换为追加模式？'),
        content: const _UiLabel('编辑框将清空，保存时会把新增内容追加到原文件。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const _UiLabel('切换'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      append = true;
      controller.text = '';
      saved = '';
      dirty = false;
      error = null;
    });
  }

  void _changed() {
    final next = controller.text != saved;
    if (next != dirty) setState(() => dirty = next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = dark
        ? builtinAllThemes['atom-one-dark']!
        : builtinAllThemes['atom-one-light']!;
    final background = theme['root']?.backgroundColor ?? Colors.white;
    final foreground = theme['root']?.color ?? const Color(0xFF383A42);
    return MacFileWindow(
      title: widget.name,
      modified: dirty,
      onSave: readOnly ? null : () => save(shortcut: true),
      path: widget.path,
      large: large,
      dark: dark,
      background: background,
      error: error,
      hint: readOnly
          ? 'Esc 关闭'
          : _mac
          ? '⌘S 保存 · Esc 关闭'
          : 'Ctrl+S 保存 · Esc 关闭',
      status: readOnly
          ? _ui(context, '只读')
          : dirty
          ? '未保存'
          : (append ? '追加模式' : null),
      statusColor: dark ? const Color(0xFFE0A44A) : const Color(0xFFB06A00),
      onToggleLarge: () => setState(() => large = !large),
      onToggleDark: () => setState(() => dark = !dark),
      onClose: close,
      actions: readOnly
          ? const []
          : [
              if (widget.allowAppend && !append)
                TextButton(
                  onPressed: saving ? null : switchToAppend,
                  child: const _UiLabel('追加模式'),
                ),
              const SizedBox(width: 4),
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
                  textStyle: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
            ],
      child: Column(
        children: [
          if (widget.header != null)
            Theme(
              data: ThemeData(
                brightness: dark ? Brightness.dark : Brightness.light,
                fontFamily: 'sans-serif',
              ),
              child: widget.header!,
            ),
          Expanded(child: _editor(theme, background, foreground)),
          _positionBar(),
        ],
      ),
    );
  }

  Widget _editor(
    Map<String, TextStyle> theme,
    Color background,
    Color foreground,
  ) => CodeEditor(
    controller: controller,
    readOnly: readOnly || (saving && append),
    showCursorWhenReadOnly: false,
    wordWrap: false,
    onChanged: (_) => _changed(),
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
    // 左侧行号；颜色默认跟随编辑器文本样式，明暗主题各自适配。
    indicatorBuilder: (context, editingController, chunkController, notifier) =>
        Padding(
          padding: const EdgeInsets.only(left: 10, right: 6),
          child: DefaultCodeLineNumber(
            controller: editingController,
            notifier: notifier,
            minNumberCount: 2,
          ),
        ),
    leadingDivider: Container(
      width: 1,
      color: dark ? const Color(0xFF2C2F34) : const Color(0xFFE9EDF3),
    ),
    style: CodeEditorStyle(
      fontSize: 13.5 * zoom / 100,
      fontFamily: _mac ? 'Menlo' : 'Consolas',
      fontFamilyFallback: const ['SF Mono', 'Menlo', 'Consolas', 'monospace'],
      textColor: foreground,
      backgroundColor: background,
      cursorColor: brandBlue,
      cursorWidth: 2,
      selectionColor: brandBlue.withValues(alpha: 0.20),
      highlightColor: const Color(0xFFFFF2A8),
      codeTheme: CodeHighlightTheme(
        languages: {
          (mode.name ?? 'code').toLowerCase(): CodeHighlightThemeMode(
            mode: mode,
          ),
        },
        theme: theme,
      ),
    ),
  );

  /// 底部行 / 列指示，沿用旧编辑器的光标位置显示。
  Widget _positionBar() => Container(
    height: 24,
    padding: const EdgeInsets.symmetric(horizontal: 12),
    decoration: BoxDecoration(
      color: dark ? const Color(0xFF202226) : const Color(0xFFF7F8FA),
      border: Border(
        top: BorderSide(
          color: dark ? const Color(0xFF2C2F34) : const Color(0xFFE9EDF3),
        ),
      ),
    ),
    alignment: Alignment.centerLeft,
    child: Row(
      children: [
        Expanded(
          child: ValueListenableBuilder<CodeLineEditingValue>(
            valueListenable: controller,
            builder: (context, value, child) {
              final selection = controller.selection;
              return Text(
                '行 ${selection.extentIndex + 1} · 列 ${selection.extentOffset + 1}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: dark
                      ? const Color(0xFF8A9099)
                      : const Color(0xFF8993A7),
                ),
              );
            },
          ),
        ),
        Flexible(
          child: Text(
            mode.name ?? 'Text',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              color: dark ? Colors.white70 : Colors.black54,
            ),
          ),
        ),
        _zoomButton(
          '缩小字号',
          Icons.remove,
          zoom > 50 ? () => setZoom(zoom - 10) : null,
        ),
        Tooltip(
          message: _ui(context, '重置字号'),
          child: InkWell(
            onTap: () => setZoom(100),
            child: SizedBox(
              width: 46,
              child: Center(
                child: Text(
                  '$zoom%',
                  style: TextStyle(
                    fontSize: 12,
                    color: dark ? Colors.white : Colors.black87,
                  ),
                ),
              ),
            ),
          ),
        ),
        _zoomButton(
          '放大字号',
          Icons.add,
          zoom < 300 ? () => setZoom(zoom + 10) : null,
        ),
      ],
    ),
  );

  Widget _zoomButton(String label, IconData icon, VoidCallback? action) =>
      SizedBox(
        width: 28,
        height: 24,
        child: IconButton(
          tooltip: _ui(context, label),
          onPressed: action,
          icon: Icon(icon, size: 15),
          padding: EdgeInsets.zero,
          color: dark ? Colors.white : Colors.black87,
        ),
      );
}

/// 直接打开内存图片时也使用同一个图片浏览入口。
void openImageFileWindow(
  BuildContext context, {
  required String name,
  required String path,
  required Uint8List bytes,
}) {
  openGalleryWindow(
    context,
    images: [
      GalleryImage(
        name: name,
        path: path,
        size: bytes.length,
        read: () async => bytes,
      ),
    ],
    initialIndex: 0,
  );
}

void openGalleryWindow(
  BuildContext context, {
  required List<GalleryImage> images,
  required int initialIndex,
  bool startInGrid = false,
  String directory = '',
  List<String> folders = const [],
  bool showHidden = false,
}) {
  if (images.isEmpty) return;
  // 从桌面 Overlay 定位窗口管理器，菜单和弹层的 context 可能在窗口树外。
  final desktop = _desktopOverlayKey.currentContext
      ?.findAncestorStateOfType<_DesktopWindowsState>();
  if (desktop != null) {
    desktop.open(
      'image-viewer',
      gallery: GalleryAlbum(
        images: images,
        index: initialIndex,
        startInGrid: startInGrid,
        directory: directory,
        folders: folders,
        showHidden: showHidden,
      ),
    );
    return;
  }
  // 侧栏布局没有 Dock，继续使用可独立移动的图片浮窗。
  final first = images[initialIndex];
  _openFloatingEditor(
    context,
    (_, close) => FileImageWindow.gallery(
      images: images,
      initialIndex: initialIndex,
      startInGrid: startInGrid,
      onClose: () => close(),
    ),
    title: startInGrid ? _ui(context, '图片浏览') : first.name,
    iconAsset: 'assets/macos-icons/image-viewer.png',
  );
}

class FileImageWindow extends StatefulWidget {
  const FileImageWindow({
    super.key,
    required this.name,
    required this.path,
    required Uint8List this.bytes,
    this.onClose,
  }) : images = const [],
       initialIndex = 0,
       startInGrid = false;

  FileImageWindow.gallery({
    super.key,
    required this.images,
    required this.initialIndex,
    required this.startInGrid,
    this.onClose,
  }) : name = images[initialIndex].name,
       path = images[initialIndex].path,
       bytes = null;

  final String name, path;
  final Uint8List? bytes;
  final List<GalleryImage> images;
  final int initialIndex;
  final bool startInGrid;
  final VoidCallback? onClose;

  @override
  State<FileImageWindow> createState() => _FileImageWindowState();
}

class _FileImageWindowState extends State<FileImageWindow> {
  final browser = GlobalKey<_ImageBrowserPanelState>();
  late final images = widget.bytes == null
      ? widget.images
      : [
          GalleryImage(
            name: widget.name,
            path: widget.path,
            size: widget.bytes!.length,
            read: () async => widget.bytes!,
          ),
        ];
  late int index = widget.initialIndex;
  bool large = false;
  bool? night;

  void close() =>
      widget.onClose != null ? widget.onClose!() : Navigator.pop(context);

  @override
  Widget build(BuildContext context) {
    final dark = night ?? Theme.of(context).brightness == Brightness.dark;
    final current = images[index];
    return MacFileWindow(
      title: current.name,
      path: current.path,
      large: large,
      dark: dark,
      status: current.size == null ? null : _formatSize(current.size),
      statusColor: dark ? const Color(0xFFBFC4CC) : muted,
      hint: _ui(context, images.length > 1 ? '← → 切换 · 空格播放' : '双击缩放 · Esc 关闭'),
      onToggleLarge: () => setState(() => large = !large),
      onToggleDark: () => setState(() => night = !dark),
      onClose: close,
      onEscape: () {
        if (browser.currentState?.escape() != true) close();
      },
      child: Theme(
        data: dark ? ThemeData.dark() : ThemeData.light(),
        child: ImageBrowserPanel(
          key: browser,
          initialImages: images,
          initialIndex: widget.initialIndex,
          startInGrid: widget.startInGrid,
          onSelected: (value) => setState(() => index = value),
        ),
      ),
    );
  }
}

/// 内置窗口无法渲染的类型：给出说明而不是把二进制当文本显示。
class FileUnsupportedWindow extends StatefulWidget {
  const FileUnsupportedWindow({
    super.key,
    required this.name,
    required this.path,
    this.reason,
  });

  final String name;
  final String path;
  final String? reason;

  @override
  State<FileUnsupportedWindow> createState() => _FileUnsupportedWindowState();
}

class _FileUnsupportedWindowState extends State<FileUnsupportedWindow> {
  bool large = false, dark = false;

  @override
  Widget build(BuildContext context) {
    final background = dark ? const Color(0xFF1B1D21) : const Color(0xFFF3F4F6);
    final foreground = dark ? const Color(0xFFE8EAED) : ink;
    final sub = dark ? const Color(0xFF8A9099) : muted;
    return MacFileWindow(
      title: widget.name,
      path: widget.path,
      large: large,
      dark: dark,
      background: background,
      maxWidth: 620,
      maxHeight: 420,
      hint: 'Esc 关闭',
      onToggleLarge: () => setState(() => large = !large),
      onToggleDark: () => setState(() => dark = !dark),
      onClose: () {
        final floating = context
            .getInheritedWidgetOfExactType<_FloatingEditorScope>();
        if (floating != null) {
          floating.close(false);
        } else {
          Navigator.pop(context);
        }
      },
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.insert_drive_file_outlined, size: 54, color: sub),
              const SizedBox(height: 14),
              _UiLabel(
                '该类型不支持内置预览',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: foreground,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                widget.reason ?? '可下载后在本地打开查看。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: sub),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MovableFileFrame extends StatefulWidget {
  const _MovableFileFrame({
    required this.large,
    required this.maxWidth,
    required this.maxHeight,
    this.inset = 80,
    this.onRestore,
    required this.builder,
  });
  final bool large;
  final double maxWidth, maxHeight, inset;
  final VoidCallback? onRestore;
  final Widget Function(ValueChanged<Offset>, double width) builder;
  @override
  State<_MovableFileFrame> createState() => _MovableFileFrameState();
}

class _MovableFileFrameState extends State<_MovableFileFrame> {
  final geometry = ValueNotifier<Rect?>(null);
  Offset pointer = Offset.zero;
  bool restoring = false;

  @override
  void didUpdateWidget(_MovableFileFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.large) restoring = false;
  }

  // One pointer event can deliver several deltas before the next frame.
  bool beginRestore() {
    if (!widget.large || restoring || widget.onRestore == null) return false;
    restoring = true;
    widget.onRestore!();
    return true;
  }

  Rect? get normal => geometry.value;
  set normal(Rect? value) => geometry.value = value;

  @override
  void dispose() {
    geometry.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, c) {
      final area = c.biggest;
      final initial = Size(
        min(widget.maxWidth, max(360, area.width - widget.inset)),
        min(widget.maxHeight, max(260, area.height - widget.inset)),
      );
      final preferred =
          normal ??
          Rect.fromCenter(
            center:
                Offset(area.width / 2, area.height / 2) +
                (context
                        .dependOnInheritedWidgetOfExactType<
                          _FloatingEditorScope
                        >()
                        ?.offset ??
                    Offset.zero),
            width: initial.width,
            height: initial.height,
          );
      Rect fit(Rect r) {
        final w = r.width.clamp(min(360.0, area.width), area.width).toDouble();
        final h = r.height
            .clamp(min(260.0, area.height), area.height)
            .toDouble();
        return Rect.fromLTWH(
          r.left.clamp(0.0, max(0, area.width - w)),
          r.top.clamp(0.0, max(0, area.height - h)),
          w,
          h,
        );
      }

      final rect = widget.large
          ? Rect.fromLTWH(
              8,
              8,
              max(0, area.width - 16),
              max(0, area.height - 16),
            )
          : fit(preferred);
      return Stack(
        children: [
          ValueListenableBuilder<Rect?>(
            valueListenable: geometry,
            builder: (_, position, child) => Positioned.fromRect(
              rect: widget.large ? rect : fit(position ?? preferred),
              child: child!,
            ),
            child: RepaintBoundary(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Listener(
                    onPointerDown: (event) => pointer = event.localPosition,
                    child: widget.builder((delta) {
                      if (beginRestore()) {
                        // Keep the same point of the title bar under the cursor.
                        final saved = fit(preferred);
                        normal = Rect.fromLTWH(
                          rect.left +
                              pointer.dx *
                                  (1 - saved.width / max(1, rect.width)),
                          rect.top,
                          saved.width,
                          saved.height,
                        );
                      }
                      if (!widget.large || restoring) {
                        normal = fit((normal ?? preferred).shift(delta));
                      }
                    }, rect.width),
                  ),
                  if (!widget.large || widget.onRestore != null)
                    for (final edge in const [
                      Alignment.topLeft,
                      Alignment.topCenter,
                      Alignment.topRight,
                      Alignment.centerLeft,
                      Alignment.centerRight,
                      Alignment.bottomLeft,
                      Alignment.bottomCenter,
                      Alignment.bottomRight,
                    ])
                      Align(
                        alignment: edge,
                        child: MouseRegion(
                          cursor: edge.x == 0
                              ? SystemMouseCursors.resizeUpDown
                              : edge.y == 0
                              ? SystemMouseCursors.resizeLeftRight
                              : _DiagonalResizeCursor(edge.x != edge.y),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onPanUpdate: (e) => setState(() {
                              final current = beginRestore()
                                  ? fit(rect)
                                  : fit(normal ?? preferred);
                              final l = edge.x < 0
                                  ? (current.left + e.delta.dx).clamp(
                                      0.0,
                                      current.right - min(360.0, area.width),
                                    )
                                  : current.left;
                              final t = edge.y < 0
                                  ? (current.top + e.delta.dy).clamp(
                                      0.0,
                                      current.bottom - min(260.0, area.height),
                                    )
                                  : current.top;
                              final r = edge.x > 0
                                  ? (current.right + e.delta.dx).clamp(
                                      current.left + min(360.0, area.width),
                                      area.width,
                                    )
                                  : current.right;
                              final b = edge.y > 0
                                  ? (current.bottom + e.delta.dy).clamp(
                                      current.top + min(260.0, area.height),
                                      area.height,
                                    )
                                  : current.bottom;
                              normal = Rect.fromLTRB(l, t, r, b);
                            }),
                            child: SizedBox(
                              width: edge.x == 0
                                  ? max(0, rect.width - 36)
                                  : edge.y == 0
                                  ? 6
                                  : 18,
                              height: edge.y == 0
                                  ? max(0, rect.height - 36)
                                  : edge.x == 0
                                  ? 6
                                  : 18,
                            ),
                          ),
                        ),
                      ),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );
}

final _floatingEditors = <OverlayEntry, VoidCallback>{};
final _activeEditor = ValueNotifier<OverlayEntry?>(null);
final _editorDock = ValueNotifier<int>(0);
final _editorTitles = <OverlayEntry, String>{};
final _editorIcons = <OverlayEntry, String>{};

class _EditorDockActions {
  _EditorDockActions({required this.restore, required this.hide});
  final VoidCallback restore, hide;
  VoidCallback? requestClose;
}

final _editorActions = <OverlayEntry, _EditorDockActions>{};
// 单独最小化的文件只在用户从 Dock 或「窗口」菜单选中它时才恢复。
final _minimizedEditors = <OverlayEntry>{};

/// 浮层编辑器是否被「点桌面」收起。收起时用 Offstage 隐藏，不销毁状态。
final _editorsHidden = ValueNotifier<bool>(false);

/// 点桌面时收起所有浮层编辑器（文件窗口由 `_DesktopWindows` 自己最小化）。
void hideFloatingEditors() {
  if (_floatingEditors.isEmpty || _editorsHidden.value) return;
  _editorsHidden.value = true;
  _activeEditor.value = null;
}

/// 有编辑器重新打开或被激活时，把收起的浮层放回来。
void _showFloatingEditors() {
  if (_editorsHidden.value) _editorsHidden.value = false;
}

void _closeFloatingEditors() {
  for (final close in _floatingEditors.values.toList()) {
    close();
  }
}

class _FloatingEditorScope extends InheritedWidget {
  const _FloatingEditorScope({
    required this.dock,
    required this.close,
    required this.minimize,
    required this.offset,
    required this.active,
    required super.child,
  });
  final _EditorDockActions dock;
  final ValueChanged<bool> close;
  final VoidCallback? minimize;
  final Offset offset;
  final bool active;
  @override
  bool updateShouldNotify(_FloatingEditorScope oldWidget) =>
      oldWidget.active != active;
}

/// 打开一个浮层窗口；[builder] 会拿到一个 close 回调，用它关闭窗口。
///
/// 浮层不是路由，**不能**用 `Navigator.pop` 关闭，否则会把底层页面弹掉（黑屏）。
void _openFloatingEditor(
  BuildContext context,
  Widget Function(BuildContext context, void Function([bool saved]) close)
  builder, {
  ValueChanged<bool>? onClosed,
  String title = '编辑器',
  String iconAsset = 'assets/macos-icons/text.png',
}) {
  final overlay =
      _desktopOverlayKey.currentState ?? Overlay.of(context, rootOverlay: true);
  final inherited = InheritedTheme.capture(from: context, to: overlay.context);
  final offset = Offset(
    (_floatingEditors.length % 5) * 24.0,
    (_floatingEditors.length % 5) * 20.0,
  );
  late OverlayEntry entry;
  var closed = false;
  void focusPrevious() {
    if (_activeEditor.value != entry) return;
    _activeEditor.value = _floatingEditors.keys
        .where((other) => !_minimizedEditors.contains(other))
        .lastOrNull;
  }

  void minimize() {
    if (closed || !_minimizedEditors.add(entry)) return;
    focusPrevious();
    entry.markNeedsBuild();
  }

  void close([bool saved = false]) {
    if (closed) return;
    closed = true;
    _floatingEditors.remove(entry);
    _minimizedEditors.remove(entry);
    _editorTitles.remove(entry);
    _editorIcons.remove(entry);
    _editorActions.remove(entry);
    _editorDock.value++;
    focusPrevious();
    entry.remove();
    entry.dispose();
    onClosed?.call(saved);
  }

  void raise() {
    _floatingEditors.remove(entry);
    _floatingEditors[entry] = close;
    overlay.rearrange([entry], below: entry);
    _activeEditor.value = entry;
  }

  final dock = _EditorDockActions(
    hide: minimize,
    restore: () {
      if (closed) return;
      _showFloatingEditors();
      if (_minimizedEditors.remove(entry)) entry.markNeedsBuild();
      raise();
    },
  );

  entry = OverlayEntry(
    builder: (_) => inherited.wrap(
      ValueListenableBuilder<bool>(
        valueListenable: _editorsHidden,
        builder: (_, hidden, child) {
          final offstage = hidden || _minimizedEditors.contains(entry);
          final content = ExcludeFocus(excluding: offstage, child: child!);
          if (overlay != _desktopOverlayKey.currentState) {
            return Offstage(offstage: offstage, child: content);
          }
          return _WindowMinimize(
            minimized: offstage,
            target: GlobalObjectKey(entry),
            child: content,
          );
        },
        child: ValueListenableBuilder<OverlayEntry?>(
          valueListenable: _activeEditor,
          builder: (_, active, child) => _FloatingEditorScope(
            dock: dock,
            close: close,
            minimize: overlay == _desktopOverlayKey.currentState
                ? minimize
                : null,
            offset: offset,
            active: active == entry,
            child: FocusScope(
              autofocus: true,
              child: Listener(
                behavior: HitTestBehavior.deferToChild,
                onPointerDown: (_) {
                  if (_activeEditor.value == entry) return;
                  raise();
                },
                child: child,
              ),
            ),
          ),
          child: Builder(builder: (context) => builder(context, close)),
        ),
      ),
    ),
  );
  _floatingEditors[entry] = close;
  _editorTitles[entry] = title;
  _editorIcons[entry] = iconAsset;
  _editorActions[entry] = dock;
  _editorDock.value++;
  overlay.insert(entry);
  _showFloatingEditors();
  _activeEditor.value = entry;
}

Widget _editorBackground(Widget child) => Listener(
  behavior: HitTestBehavior.translucent,
  onPointerDown: (_) => _activeEditor.value = null,
  child: child,
);
