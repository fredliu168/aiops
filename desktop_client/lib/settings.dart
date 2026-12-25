part of 'main.dart';

bool _english(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'en' &&
    context.findAncestorStateOfType<_AppState>() != null;

String _ui(BuildContext context, String label) =>
    _english(context) ? _englishLabels[label] ?? label : label;

class _UiLabel extends StatelessWidget {
  const _UiLabel(this.label, {this.style});
  final String label;
  final TextStyle? style;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = style?.color;
    final adapt =
        theme.brightness == Brightness.dark && (color == muted || color == ink);
    return Text(
      _ui(context, label),
      style: adapt
          ? style?.copyWith(
              color: color == ink
                  ? theme.colorScheme.onSurface
                  : theme.colorScheme.onSurfaceVariant,
            )
          : style,
    );
  }
}

const _settingsHeading = TextStyle(
  fontSize: 21,
  fontWeight: FontWeight.w700,
  letterSpacing: -.3,
);
const _settingsSubheading = TextStyle(
  fontSize: 14,
  fontWeight: FontWeight.w600,
  letterSpacing: 0,
);

class _SettingsRow extends StatelessWidget {
  const _SettingsRow(this.title, {this.detail, this.control, this.onTap});
  final String title;
  final String? detail;
  final Widget? control;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _UiLabel(
          title,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
        if (detail != null) ...[
          const SizedBox(height: 3),
          Text(
            detail!,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.35,
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(9),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 13),
        child: LayoutBuilder(
          builder: (_, c) {
            if (control == null) return label;
            if (c.maxWidth < 260 ||
                MediaQuery.textScalerOf(context).scale(13) > 18) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [label, const SizedBox(height: 8), control!],
              );
            }
            return Row(
              children: [
                Expanded(child: label),
                const SizedBox(width: 10),
                control!,
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SettingsSegments<T extends Object> extends StatelessWidget {
  const _SettingsSegments({
    required this.choices,
    required this.value,
    required this.onChanged,
  });
  final Map<T, String> choices;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return CupertinoSlidingSegmentedControl<T>(
      backgroundColor: theme.colorScheme.onSurface.withValues(alpha: .09),
      thumbColor: theme.brightness == Brightness.dark
          ? const Color(0xff606066)
          : Colors.white,
      groupValue: value,
      onValueChanged: (v) {
        if (v != null) onChanged(v);
      },
      children: {
        for (final entry in choices.entries)
          entry.key: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            child: Text(
              _ui(context, entry.value),
              style: theme.textTheme.bodyMedium!.copyWith(
                fontSize: 12,
                color: theme.colorScheme.onSurface,
                letterSpacing: 0,
              ),
            ),
          ),
      },
    );
  }
}

class _GeneralSettings extends StatelessWidget {
  const _GeneralSettings({
    required this.server,
    required this.version,
    required this.onOpenMcp,
  });
  final ServerProfile? server;
  final String? version;
  final VoidCallback onOpenMcp;

  @override
  Widget build(BuildContext context) {
    final app = context.findAncestorStateOfType<_AppState>()!;
    final desktop = _Appearance.of(context)!.desktop;
    final active = server;
    final name = active == null
        ? null
        : active.name.isEmpty
        ? Uri.parse(active.origin).authority
        : active.name;
    Widget group(Widget first, Widget second) => Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [first, const Divider(), second],
        ),
      ),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _UiLabel('通用', style: _settingsHeading),
          const SizedBox(height: 16),
          group(
            _SettingsRow(
              '界面样式',
              control: _SettingsSegments<bool>(
                choices: const {false: '现有样式', true: '桌面样式'},
                value: desktop,
                onChanged: (value) => app.changeAppearance(desktopStyle: value),
              ),
            ),
            _SettingsRow(
              '界面语言',
              control: _SettingsSegments<String>(
                choices: const {'zh': '中文', 'en': 'English'},
                value: _english(context) ? 'en' : 'zh',
                onChanged: (value) => app.changeAppearance(locale: value),
              ),
            ),
          ),
          const SizedBox(height: 26),
          const _UiLabel('当前服务器', style: _settingsSubheading),
          const SizedBox(height: 10),
          group(
            _SettingsRow(
              '服务端版本',
              detail: name == null
                  ? _ui(context, '请先连接服务器')
                  : '$name · ${version ?? _ui(context, '当前服务端未提供版本信息')}',
            ),
            _SettingsRow(
              'AI 访问密钥（MCP）',
              detail: _ui(
                context,
                active == null
                    ? '连接服务器后可配置 AI 访问密钥'
                    : '允许 AI 通过密钥上传下载文件、执行命令和控制容器',
              ),
              control: const Icon(Icons.chevron_right_rounded, size: 19),
              onTap: onOpenMcp,
            ),
          ),
        ],
      ),
    );
  }
}

class _AppearanceSettings extends StatelessWidget {
  const _AppearanceSettings();

  @override
  Widget build(BuildContext context) {
    final app = context.findAncestorStateOfType<_AppState>()!;
    final appearance = _Appearance.of(context)!;
    final selected = appearance.wallpaper ?? _defaultWallpaper;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final wallpapers = {
      ..._wallpapers,
      if (!_wallpapers.containsKey(selected)) selected: '自定义',
    };
    final controls = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _SettingsRow(
          '深色窗口',
          detail: _ui(context, '在本机保存外观偏好'),
          control: Semantics(
            label: _ui(context, '深色窗口'),
            child: Switch.adaptive(
              value: app.dark,
              onChanged: (value) => app.changeAppearance(night: value),
              activeTrackColor: _settingsBlue,
              inactiveTrackColor: const Color(0xffb5b6bd),
              inactiveThumbColor: Colors.white,
              activeThumbColor: Colors.white,
              trackOutlineColor: const WidgetStatePropertyAll(
                Colors.transparent,
              ),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ),
        const Divider(),
        _SettingsRow(
          '还原外观',
          detail: _ui(context, '恢复默认壁纸和浅色窗口'),
          control: TextButton(
            style: TextButton.styleFrom(
              backgroundColor: colors.onSurface.withValues(alpha: .065),
              foregroundColor: colors.onSurface,
            ),
            onPressed: () {
              app.resetWallpaper();
              app.changeAppearance(night: false);
            },
            child: const _UiLabel('恢复默认'),
          ),
        ),
      ],
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _UiLabel('桌面与外观', style: _settingsHeading),
          const SizedBox(height: 14),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 17, vertical: 6),
              child: LayoutBuilder(
                builder: (_, c) => Row(
                  children: [
                    if (c.maxWidth >= 450) ...[
                      _DisplayPreview(wallpaper: selected, dark: app.dark),
                      const SizedBox(width: 22),
                    ],
                    Expanded(child: controls),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 19),
          Row(
            children: [
              const Expanded(child: _UiLabel('壁纸', style: _settingsSubheading)),
              TextButton.icon(
                onPressed: app.chooseWallpaper,
                icon: const Icon(Icons.add_rounded, size: 17),
                label: const _UiLabel('选择图片…'),
              ),
            ],
          ),
          if (!appearance.desktop)
            _UiLabel(
              '选择壁纸后将切换到桌面样式。',
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          const SizedBox(height: 7),
          LayoutBuilder(
            builder: (context, bounds) {
              final count = bounds.maxWidth < 320
                  ? 1
                  : wallpapers.length > 4 && bounds.maxWidth >= 480
                  ? 3
                  : 2;
              final width = (bounds.maxWidth - (count - 1) * 10) / count;
              return Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final entry in wallpapers.entries)
                    SizedBox(
                      width: width,
                      height: (width * .47).clamp(90.0, 134.0),
                      child: _WallpaperChoice(
                        id: entry.key,
                        label: entry.value,
                        selected: selected == entry.key,
                        onTap: () => app.selectWallpaper(entry.key),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

/// A scaled desktop with the actual selected artwork and a sample window.
class _DisplayPreview extends StatelessWidget {
  const _DisplayPreview({required this.wallpaper, required this.dark});
  final String wallpaper;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final window = dark ? const Color(0xff242427) : Colors.white;
    final ink = dark ? Colors.white24 : Colors.black12;
    return ExcludeSemantics(
      child: SizedBox(
        width: 180,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: 108,
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                color: const Color(0xff19191b),
                borderRadius: BorderRadius.circular(8),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black12,
                    offset: Offset(0, 3),
                    blurRadius: 7,
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _DesktopWallpaper(path: wallpaper),
                    Center(
                      child: Container(
                        width: 110,
                        height: 64,
                        decoration: BoxDecoration(
                          color: window,
                          borderRadius: BorderRadius.circular(4),
                          boxShadow: const [
                            BoxShadow(
                              color: Colors.black26,
                              blurRadius: 8,
                              offset: Offset(0, 3),
                            ),
                          ],
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                              ),
                              color: dark
                                  ? const Color(0xff414146)
                                  : const Color(0xffefefef),
                              height: 10,
                              child: Row(
                                children: [
                                  for (final color in const [
                                    Color(0xfff55b57),
                                    Color(0xfffabc2e),
                                    Color(0xff30c942),
                                  ])
                                    Padding(
                                      padding: const EdgeInsets.only(right: 2),
                                      child: CircleAvatar(
                                        radius: 1.7,
                                        backgroundColor: color,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Expanded(
                              child: Row(
                                children: [
                                  Container(
                                    width: 32,
                                    color: ink,
                                    alignment: Alignment.topCenter,
                                    padding: const EdgeInsets.all(4),
                                    child: Container(
                                      height: 6,
                                      decoration: BoxDecoration(
                                        color: _settingsBlue,
                                        borderRadius: BorderRadius.circular(2),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceEvenly,
                                      children: [
                                        for (var i = 0; i < 3; i++)
                                          Row(
                                            children: [
                                              const SizedBox(width: 7),
                                              const Icon(
                                                Icons.folder_rounded,
                                                size: 11,
                                                color: Color(0xff54baff),
                                              ),
                                              const SizedBox(width: 5),
                                              Container(
                                                width: [30.0, 42.0, 25.0][i],
                                                height: 3,
                                                color: ink,
                                              ),
                                            ],
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Container(
              width: 32,
              height: 12,
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xff888991), Color(0xffdfdfe3)],
                ),
              ),
            ),
            Container(
              width: 57,
              height: 3,
              decoration: BoxDecoration(
                color: const Color(0xffb9bac0),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WallpaperChoice extends StatelessWidget {
  const _WallpaperChoice({
    required this.id,
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final String id, label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    button: true,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: Stack(
        fit: StackFit.expand,
        children: [
          _DesktopWallpaper(path: id),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Color(0x85000000)],
                stops: [.5, 1],
              ),
            ),
          ),
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: onTap,
              hoverColor: Colors.white12,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Text(
                        _ui(context, label),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          shadows: [
                            Shadow(color: Colors.black38, blurRadius: 3),
                          ],
                        ),
                      ),
                    ),
                    if (selected)
                      const Icon(
                        Icons.check_circle_rounded,
                        size: 18,
                        color: Colors.white,
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (selected)
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: _settingsBlue, width: 3),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

const _englishLabels = <String, String>{
  '编辑': 'Edit',
  '显示': 'View',
  '打开': 'Open',
  '隐藏': 'Hide',
  '退出': 'Quit',
  '窗口': 'Window',
  '帮助': 'Help',
  '设置': 'Settings',
  '桌面与外观': 'Desktop & Appearance',
  '通用设置': 'General',
  '通用': 'General',
  '已连接': 'Connected',
  '未连接服务器': 'Not connected',
  '偏好设置': 'Preferences',
  '服务器': 'Server',
  '连接服务器后可查看 SSH 与端口': 'Connect to a server to view SSH and ports',
  '选择壁纸后将切换到桌面样式。': 'Choosing a wallpaper switches to desktop mode.',
  '壁纸': 'Wallpaper',
  '金门大桥日落': 'Golden Gate',
  '暮色山丘': 'Dusk',
  '霞光山峦': 'Twilight Peaks',
  '选择图片…': 'Choose image…',
  '自定义': 'Custom',
  '深色窗口': 'Dark windows',
  '在本机保存外观偏好': 'Appearance is saved on this device',
  '还原外观': 'Reset appearance',
  '恢复默认壁纸和浅色窗口': 'Restore the default wallpaper and light windows',
  '恢复默认': 'Reset',
  '更换壁纸…': 'Change wallpaper…',
  '恢复默认壁纸': 'Reset wallpaper',
  '还原图标位置': 'Reset icon positions',
  '无法保存桌面图标位置': 'Could not save desktop icon positions',
  '图片浏览': 'Photos',
  '音乐播放器': 'Music Player',
  '星巡': 'Xingxun',
  '夜航': 'Nightfall',
  '晨光': 'Daybreak',
  '播放列表': 'Queue',
  '播放进度': 'Playback position',
  '添加目录': 'Add folder',
  '添加服务器目录': 'Add server folder',
  '请先连接服务器再添加目录': 'Connect to a server before adding a folder',
  '选择服务器目录': 'Choose server folder',
  '添加此目录': 'Add this folder',
  '包含子目录': 'Include subfolders',
  '正在扫描子目录…': 'Scanning subfolders…',
  '未找到可播放的音频': 'No playable audio found',
  '歌曲已在播放列表中': 'All tracks are already in the queue',
  '打开本地音乐': 'Open local music',
  '添加试听曲': 'Add demo tracks',
  '无法添加音乐，请检查文件格式和读取权限':
      'Could not add music. Check the file format and read permissions.',
  '清空列表': 'Clear queue',
  '清空': 'Clear',
  '从列表移除': 'Remove from queue',
  '停止播放并移除所有歌曲？原文件会保留。':
      'Stop playback and clear the queue? Your files will be kept.',
  '暂无歌曲': 'No songs',
  '播放失败，点击重试或切换歌曲': 'Playback failed. Retry or choose another song.',
  '播放': 'Play',
  '取消加载': 'Cancel loading',
  '上一首': 'Previous track',
  '下一首': 'Next track',
  '空格 播放或暂停      ← → 切歌': 'Space  Play or pause      ← →  Change track',
  '随机播放': 'Shuffle',
  '关闭循环': 'Repeat off',
  '列表循环': 'Repeat all',
  '单曲循环': 'Repeat one',
  '音量': 'Volume',
  '静音': 'Mute',
  '取消静音': 'Unmute',
  '浏览图片': 'Browse images',
  '此目录没有图片': 'No images in this folder',
  '选择子目录查看图片': 'Choose a subfolder to browse images',
  '无法读取服务器目录': 'Unable to read the server folder',
  '目录读取超时': 'Folder loading timed out',
  '同级目录': 'Sibling folders',
  '请输入工作目录内的路径': 'Enter a path within the workspace',
  '无法显示此图片': 'Unable to display this image',
  '无法显示缩略图': 'Unable to display the thumbnail',
  '图片读取超时': 'Image loading timed out',
  '当前服务器不支持此图片的缩略图': 'Thumbnail unavailable on this server',
  '缩略图服务繁忙，请稍后重试': 'Thumbnail service busy. Try again shortly.',
  '图片尺寸过大，无法生成缩略图': 'Image dimensions exceed the thumbnail limit',
  '不支持的图片格式': 'Unsupported image format',
  '图片解码或缩放失败': 'Unable to decode or resize this image',
  '图片超过 128 MiB': 'Image exceeds 128 MiB',
  '重试': 'Retry',
  '缩略图': 'Thumbnails',
  '大图': 'Single photo',
  '放大': 'Zoom in',
  '缩小': 'Zoom out',
  '适合窗口': 'Fit to window',
  '上一张': 'Previous image',
  '下一张': 'Next image',
  '播放幻灯片': 'Play slideshow',
  '暂停播放': 'Pause',
  '继续播放': 'Resume',
  '播放间隔': 'Slide duration',
  '秒': 's',
  '退出播放': 'Exit slideshow',
  '← → 切换 · 空格播放': '← → Browse · Space to play',
  '双击缩放 · Esc 关闭': 'Double-click to zoom · Esc to close',
  '浏览器': 'Browser',
  '新建标签页': 'New tab',
  '新标签页': 'New tab',
  '关闭标签页': 'Close tab',
  '切换标签页': 'Switch tabs',
  '所有标签页': 'All tabs',
  '后退': 'Back',
  '前进': 'Forward',
  '开始页': 'Start page',
  '停止': 'Stop',
  '输入网址或搜索内容': 'Enter a URL or search',
  '复制选中内容': 'Copy selection',
  '访问': 'Go',
  '服务器出口': 'Server gateway',
  '内置浏览器支持 macOS 和 Windows': 'The built-in browser supports macOS and Windows',
  '请安装 Microsoft Edge WebView2 运行时后重试':
      'Install Microsoft Edge WebView2 Runtime and try again',
  '复制下载链接': 'Copy download link',
  '浏览器初始化失败': 'Browser initialization failed',
  '正在准备服务器代理…': 'Preparing server proxy…',
  '关闭提示': 'Dismiss',
  '开始浏览': 'Start browsing',
  '在本机浏览，通过服务器探索网络': 'Browse locally through the connected server',
  '通过 SSH 浏览，127.0.0.1 指向远端服务器': 'Browsing via SSH. 127.0.0.1 refers to the remote server.',
  '搜索或输入网址': 'Search or enter a URL',
  '前往': 'Go',
  '关于': 'About',
  '日历': 'Calendar',
  '打开日历': 'Open calendar',
  '上个月': 'Previous month',
  '下个月': 'Next month',
  '上一年': 'Previous year',
  '下一年': 'Next year',
  '今天': 'Today',
  '使用帮助': 'User guide',
  '复制到本机': 'Copy to local clipboard',
  '复制文件路径': 'Copy File Path',
  '复制文件夹路径': 'Copy Folder Path',
  '路径已复制': 'Path copied',
  '粘贴': 'Paste',
  '新增文件': 'New file',
  '新建文件夹': 'New folder',
  '新建窗口': 'New window',
  '界面样式': 'Interface style',
  '现有样式': 'Standard',
  '桌面样式': 'Desktop',
  '最小化': 'Minimize',
  '最大化': 'Maximize',
  '还原窗口': 'Restore window',
  '服务状态': 'Service status',
  '运行中': 'Running',
  '已停止': 'Stopped',
  '未知': 'Unknown',
  '正在启动': 'Starting',
  '正在停止': 'Stopping',
  '故障': 'Failed',
  'UFW 端口规则': 'UFW port rules',
  '没有匹配的显式 TCP 端口规则': 'No explicit TCP port rule matches',
  '请输入有效端口': 'Enter a valid port',

  '星巡 AI 智能运维': 'Xingxun AI',
  '应用菜单': 'Application menu',
  '系统设置': 'Settings',
  'AI 访问密钥（MCP）': 'AI access key (MCP)',
  '连接服务器后可配置 AI 访问密钥': 'Connect to a server to configure an AI access key',
  '允许 AI 通过密钥上传下载文件、执行命令和控制容器': 'Let AI upload/download files, run commands and control containers with a key',
  '尚未设置 MCP 访问密钥。配置后，AI 客户端可以通过这个密钥上传下载文件、执行命令和控制容器。': 'No MCP access key yet. Once configured, an AI client can upload/download files, run commands and control containers.',
  '密钥已过期，AI 目前无法访问': 'Key expired; AI cannot access the server',
  'AI 可以使用此密钥访问服务器': 'AI can access this server with this key',
  '密钥': 'Key',
  '创建时间': 'Created',
  '有效期': 'Expires',
  '（已过期）': ' (expired)',
  '最近使用': 'Last used',
  '永不过期': 'Never expires',
  '1 小时': '1 hour',
  '24 小时': '24 hours',
  '7 天': '7 days',
  '30 天': '30 days',
  '90 天': '90 days',
  '重置访问密钥？': 'Reset access key?',
  '旧密钥会立即失效，正在使用它的 AI 客户端需要更新配置。': 'The old key stops working immediately. Update any AI client that uses it.',
  '重置密钥': 'Reset key',
  '应用有效期': 'Apply expiry',
  '删除访问密钥？': 'Delete access key?',
  '删除后所有使用该密钥的 AI 请求都会被拒绝，可以随时重新生成。': 'All AI requests using this key will be rejected. You can generate a new one at any time.',
  '删除密钥': 'Delete key',
  '生成访问密钥': 'Generate access key',
  '收起自定义密钥': 'Hide custom key',
  '使用自定义密钥': 'Use custom key',
  '自定义密钥（至少 32 个字符）': 'Custom key (at least 32 characters)',
  '可打印 ASCII，不能包含空格': 'Printable ASCII, no spaces',
  '请先输入自定义密钥': 'Enter a custom key first',
  '保存自定义密钥': 'Save custom key',
  'MCP 接入': 'MCP connection',
  '端口映射': 'Port mapping',
  '异地组网': 'Private network',
  '连接服务器后可查看端口映射': 'Connect to a server to view port mappings',
  'SSH 与端口': 'SSH & ports',
  '请先在「我的服务器」添加服务器，再查看 MCP 地址。':
      'Add a server in My servers to see its MCP address.',
  'MCP 地址': 'MCP URL',
  '复制地址': 'Copy URL',
  '使用方法': 'How to connect',
  '复制用法': 'Copy instructions',
  '请在 PowerShell 中运行此命令。': 'Run this command in PowerShell.',
  '复制模板': 'Copy template',
  '复制命令': 'Copy command',
  '收起': 'Collapse',
  '复制失败': 'Copy failed',
  '重新读取密钥状态': 'Retry key status',
  '当前仅预览已保存的地址。请先连接这台服务器，再管理 MCP 密钥。': 'Previewing a saved address. Connect to this server to manage its MCP key.',
  '在 AI 客户端添加 MCP 服务器，选择 Streamable HTTP，粘贴上方地址。设置请求头 Authorization: Bearer <MCP_KEY>。': 'Add an MCP server in your AI client, choose Streamable HTTP and paste the URL above. Set the header Authorization: Bearer <MCP_KEY>.',
  '复制模板后，请将 <MCP_KEY> 替换为你的 MCP 访问密钥。':
      'Replace <MCP_KEY> in the copied template with your MCP access key.',
  '配置和命令已填入刚生成的密钥，请在关闭窗口前复制保存。': 'The configuration and command include your new key. Copy and save it before closing this window.',
  '复制密钥': 'Copy key',
  '密钥已复制': 'Key copied',
  '完整密钥只显示这一次，请立即复制保存。': 'The full key is shown only once. Copy it now.',
  '客户端配置示例（Claude Code / Cursor）':
      'Client configuration (Claude Code / Cursor)',
  '复制配置': 'Copy configuration',
  '配置已复制': 'Configuration copied',
  '密钥等同于服务器管理权限。请只交给可信的 AI 客户端，并设置合理的有效期；不再使用时删除或重置。': 'The key grants server administration. Give it only to a trusted AI client, set a reasonable expiry, and delete or reset it when no longer needed.',
  '服务器管理': 'Servers',
  '切换账号': 'Switch account',
  '切换管理员账号': 'Switch to administrator',
  '切换普通用户': 'Switch to regular user',
  '普通用户': 'Regular user',
  '管理员': 'Administrator',
  '管理员操作记录': 'Administrator activity',
  '操作记录': 'Activity',
  '暂无操作记录': 'No activity yet',
  '读取操作记录失败': 'Could not load activity',
  '已完成': 'Completed',
  '认证或授权无效，请重新登录': 'Authentication failed. Please sign in again.',
  '服务器管理员登录': 'Sign in as server administrator',
  '星巡管理员账号': 'Administrator username',
  '密码': 'Password',
  '登录': 'Sign in',
  '注销': 'Sign out',
  '认证中…': 'Signing in…',
  '请输入管理员账号和密码': 'Enter your administrator username and password.',
  '登录超时，请重试。': 'Sign-in timed out. Try again.',
  '当前服务端不支持账号切换，请升级服务端。': 'Update the server to enable account switching.',
  '请使用有效的管理员账号登录。': 'Sign in with a valid administrator account.',
  '服务端尚未配置管理员账号': 'No administrator account is configured on this server.',
  '认证尝试过多，请五分钟后重试': 'Too many attempts. Try again in five minutes.',
  '管理员会话已失效，已切换为普通用户。':
      'Administrator session expired. You are now a regular user.',
  '已切换为普通用户，服务端未确认注销。':
      'Switched to regular user. The server did not confirm sign-out.',
  '我的服务器': 'My servers',
  '系统配置': 'System configuration',
  '文件管理': 'Files',
  '概览': 'Monitor',
  '容器与镜像': 'Containers & images',
  'Nginx 配置': 'Nginx configuration',
  '新建 Nginx 配置': 'New Nginx configuration',
  '配置目录': 'Configuration folders',
  '全部配置': 'All configurations',
  '主配置': 'Main configuration',
  '新建配置': 'New file',
  '检查配置': 'Test configuration',
  '检查并重载': 'Test and reload',
  '检查并重载 Nginx？': 'Test and reload Nginx?',
  '配置检查通过后，将应用到当前服务器上运行的 Nginx。':
      'If the configuration passes, Nginx will reload it on this server.',
  '配置检查通过': 'Configuration test passed',
  '已重载 Nginx': 'Nginx reloaded',
  '删除配置文件？': 'Delete configuration file?',
  '删除后无法撤销。': 'This cannot be undone.',
  '搜索配置': 'Search files',
  '清除搜索': 'Clear search',
  '没有匹配的配置文件': 'No matching configuration files',
  '关闭结果': 'Close result',
  '无法读取部分目录': 'Could not read all folders',
  '操作失败': 'Operation failed',
  '（填写文件名）': '(file name)',
  '当前服务器': 'Current server',
  '服务端版本': 'Server version',
  '请先连接服务器': 'Connect to a server to see its version',
  '当前服务端未提供版本信息': 'Version unavailable on this server',
  '界面语言': 'Interface language',
  '外观': 'Appearance',
  '亮色': 'Light',
  '暗色': 'Dark',
  '完成': 'Done',
  '展开侧边栏': 'Expand sidebar',
  '收起侧边栏': 'Collapse sidebar',
  '管理并连接你的服务器': 'Manage and connect to your servers',
  '默认': 'Default',
  '还没有添加 SSH 连接': 'No SSH connections yet',
  '点击右上角「+ SSH」，填写主机、端口和用户名。':
      'Select + SSH and enter the host, port, and username.',
  '搜索名称、主机或用户名': 'Search name, host or username',
  '编辑 SSH 连接': 'Edit SSH connection',
  '已保存密码': 'Password saved',
  '未保存密码': 'Password not saved',
  '连接': 'Connect',
  '重新连接': 'Reconnect',
  'SSH 连接保存在本机，已保存的密码由系统安全存储保管。': 'SSH profiles are stored locally. Saved passwords are kept in secure storage.',
  '添加服务器': 'Add server',
  '还没有添加服务器': 'No servers yet',
  '点击右上角「添加服务器」，填写服务器 URL 和连接密钥。':
      'Select Add server and enter its URL and connection key.',
  '服务器清单保存在本机。连接密钥默认仅保留在应用运行期间。': 'Server profiles are stored locally. By default, keys are kept in memory for this session.',
  '编辑服务器': 'Edit server',
  '删除服务器': 'Remove server',
  '保存服务器': 'Save server',
  '删除服务器配置？': 'Remove server profile?',
  '服务器连接失败': 'Connection failed',
  '关闭': 'Close',
  '取消': 'Cancel',
  '删除': 'Delete',
  '保存': 'Save',
  '确认': 'Confirm',
  '确定': 'OK',
  '在线': 'Online',
  '离线': 'Offline',
  '检测中': 'Checking',
  '正在连接…': 'Connecting…',
  '点击连接管理': 'Connect',
  '服务器概览': 'Monitor',
  '返回服务器': 'Back to servers',
  '主机名称': 'Hostname',
  '系统内核': 'Kernel',
  '运行时间': 'Uptime',
  '系统负载': 'System load',
  '资源使用': 'Resources',
  '内存': 'Memory',
  '磁盘': 'Disk',
  '峰值': 'Peak',
  '采样中': 'Sampling',
  '接收数据': 'Received',
  '发送数据': 'Sent',
  '收包': 'Packets in',
  '发包': 'Packets out',
  '收包/秒': 'Packets in/s',
  '发包/秒': 'Packets out/s',
  '上传': 'Upload',
  '进程名': 'Process name',
  '用户': 'User',
  '接收': 'Received',
  '发送包': 'Pkts sent',
  '接收包': 'Pkts received',
  '统计口径': 'How traffic is measured',
  '搜索进程、用户或 PID': 'Process, user or PID',
  '正在读取进程流量…': 'Reading process traffic…',
  '暂无可用的进程流量数据': 'No process data available',
  '当前没有活动连接（TCP / UDP）': 'No active connections (TCP / UDP)',
  '在本机安全存储中保存密钥': 'Remember key in secure storage',
  '请填写完整的服务器 URL，例如 https://example.com:9100/path':
      'Enter a full server URL, such as https://example.com:9100/path',
  '连接密钥必须是 64 位十六进制字符': 'Enter a 64-character hexadecimal key.',
  'HTTP 仅允许用于本机 SSH 隧道，远程服务器请使用 HTTPS':
      'Use HTTPS for remote servers. HTTP is only available for local SSH tunnels.',
  '这台服务器已经添加': 'This server has already been added.',
  '更新本机安全存储失败': 'Could not update secure storage',
  '证书导入失败': 'Could not import the certificate',
  '私有 CA 服务器可添加 PEM 根证书': 'For a private CA, select a PEM root certificate.',
  '高级 TLS 设置（可选）': 'Advanced TLS settings (optional)',
  '忽略 HTTPS 证书验证': 'Skip HTTPS certificate verification',
  '选择 CA 根证书': 'Choose CA certificate',
  '更换 CA 根证书': 'Replace CA certificate',
  'HTTPS · 远程管理': 'HTTPS · Remote management',
  'HTTP · 本机 SSH 隧道': 'HTTP · Local SSH tunnel',
  '证书仅用于本机验证服务器身份，客户端仍会严格校验 TLS。':
      'This certificate is used locally to verify the server identity.',
  '仅用于可信网络中的临时排障；连接可能遭到中间人攻击。': 'For temporary troubleshooting on trusted networks. The connection may be intercepted.',
  '容器': 'Containers',
  '镜像': 'Images',
  '名称': 'Name',
  '操作': 'Actions',
  '状态': 'Status',
  '仓库': 'Repository',
  '标签': 'Tag',
  '大小': 'Size',
  '端口': 'Port',
  '镜像名称': 'Image name',
  '镜像 ID': 'Image ID',
  '读取中…': 'Loading…',
  '暂无资源': 'No resources',
  '搜索': 'Search',
  '搜索容器、镜像或端口': 'Search containers, images or ports',
  '搜索仓库、标签或 ID': 'Search repository, tag or ID',
  '正在读取…': 'Loading…',
  '没有匹配项': 'No matches',
  '未命名镜像': 'Unnamed image',
  '无标签': 'Untagged',
  '松开以导入镜像': 'Release to import images',
  '启动': 'Start',
  '重启': 'Restart',
  '导入': 'Import',
  '导出': 'Export',
  '上一页': 'Previous page',
  '下一页': 'Next page',
  '导出镜像到服务器': 'Export image to server',
  '从服务器导入镜像': 'Import image from server',
  '选择文件': 'Choose files',
  '从服务器路径导入': 'Import from server path',
  '拖入镜像归档文件': 'Drop image archives here',
  '个人收藏': 'Favorites',
  '位置': 'Locations',
  '全部文件': 'All Files',
  '主目录': 'Home',
  '工作目录': 'Workspace',
  '本地文件': 'Local Files',
  '刷新目录树': 'Refresh folder tree',
  '折叠': 'Collapse',
  '展开': 'Expand',
  '图标视图': 'Icon view',
  '列表视图': 'List view',
  '文件管理操作': 'File actions',
  '排序': 'Sort',
  '升序': 'Ascending',
  '降序': 'Descending',
  '全选': 'Select all',
  '取消全选': 'Deselect all',
  '只读': 'Read only',
  '此目录为空': 'This folder is empty',
  '目录': 'Directory',
  '文件': 'File',
  '类型': 'Type',
  '读写权限': 'Permissions',
  '修改时间': 'Modified',
  '显示隐藏项': 'Show hidden files',
  '新建目录': 'New folder',
  '新建文本': 'New file',
  '上传文件': 'Upload files',
  '上传文件夹': 'Upload folder',
  '转到目录': 'Go to folder',
  '刷新': 'Refresh',
  '重命名': 'Rename',
  '下载': 'Download',
  '追加文本': 'Append text',
  '编辑文本': 'Edit text',
  '预览': 'Preview',
  '复制': 'Copy',
  '发送': 'Send',
  '新对话': 'New chat',
  '历史会话': 'Chat history',
  '展开目录': 'Expand folder',
  '折叠目录': 'Collapse folder',
  '隐藏点文件': 'Hide dotfiles',
  '与 AI 对话': 'Chat with AI',
  '查看显卡信息': 'Show GPU information',
  '列出已停止的容器': 'List stopped containers',
  '查看主目录': 'Show the home directory',
  'Pi 正在思考与执行…': 'Pi is working…',
  '命令输出': 'Command output',
  '同地址留空保留已保存的密钥': 'Leave blank to keep the key for this URL',
  '本地免密模型可留空': 'Optional for local models without authentication',
  '想了解这台服务器的什么？': 'What would you like to know about this server?',
  '思考与执行过程': 'Activity',
  '执行命令': 'Run command',
  '停止生成': 'Stop generating',
  'Enter 发送 · Shift + Enter 换行': 'Enter to send · Shift + Enter for a new line',
  '上传后自动导入 Docker，单文件上限 10 GiB':
      'Uploads are imported into Docker automatically. Limit: 10 GiB per file.',
  '监听端口': 'Listening ports',
  'UFW 入站规则': 'UFW inbound rules',
  'SSH 访问': 'SSH access',
  '放行端口': 'Allow port',
  '阻止端口': 'Block port',
  '允许': 'Allow',
  '拒绝': 'Deny',
  '启动 SSH 服务': 'Start SSH service',
  '停止 SSH 服务': 'Stop SSH service',
  "开始解压": "Extract",
  "归档": "Archive",
  "目标目录不存在时会自动创建；单次最多写出 64 GiB，软链接和特殊文件会被跳过。": "Missing folders are created automatically. Extraction is limited to 64 GiB and skips symlinks and special files.",
  "目标目录（服务端绝对路径）": "Destination (absolute server path)",
  "覆盖目标目录里已存在的同名文件": "Overwrite existing files",
  "解压到指定目录": "Extract to folder",
  "复制结果": "Copy result",
  "文件名": "Filename",
  "无可显示的配置文件": "No configuration files",
  "结果已复制": "Result copied",
  "刷新端口与规则": "Refresh ports and rules",
  "应用": "Apply",
  "按进程统计上传与下载": "Traffic by process",
  "立即刷新": "Refresh now",
  "网络传输": "Network traffic",
  "64 位十六进制密钥": "64-character hexadecimal key",
  "服务器 URL": "Server URL",
  "例如：华东生产集群": "e.g. Production cluster",
  "已复制": "Copied",
  "服务器名称": "Server name",
  "服务端口": "Port",
  "连接协议": "Protocol",
  "连接密钥": "Connection key",
  "OpenAI 兼容 API 基础地址": "OpenAI-compatible API base URL",
  "上传附件": "Upload attachment",
  "保存配置": "Save configuration",
  "切换 Markdown 原文": "Toggle Markdown source",
  "删除会话": "Delete conversation",
  "删除消息": "Delete message",
  "刷新模型列表": "Refresh models",
  "回复选项": "Response options",
  "复制代码": "Copy code",
  "手动添加模型 ID": "Add model ID",
  "拖到输入框可插入路径\n拖到目录可上传文件":
      "Drag to the chat to insert a path.\nDrop files on a folder to upload.",
  "收起历史会话": "Hide history",
  "收起目录": "Hide folders",
  "暂无会话": "No conversations",
  "服务器目录": "Server folders",
  "模型配置": "Model settings",
  "添加附件": "Add attachment",
  "清空当前对话": "Clear conversation",
  "等待智能体返回进度…": "Waiting for agent activity\u2026",
  "粘贴剪贴板图片": "Paste image",
  "编辑回复": "Edit response",
  "编辑回复原文": "Edit response source",
  "询问服务器状态，或输入管理请求…": "Ask about the server or enter a request\u2026",
  "跳到最新消息": "Jump to latest",
  "重新生成": "Regenerate",
  "切换": "Switch",
  "切换为追加模式？": "Switch to append mode?",
  "恢复原始大小": "Restore size",
  "放弃修改": "Discard changes",
  "放弃未保存的修改？": "Discard unsaved changes?",
  "继续编辑": "Keep editing",
  "编辑框将清空，保存时会把新增内容追加到原文件。":
      "The editor will be cleared. Saving appends new text to the file.",
  "该类型不支持内置预览": "Preview unavailable for this file type",
  "追加模式": "Append mode",
  "常用命令 ▾": "Commands \u25be",
  "运行": "Run",
  "工作目录内的 tar 文件路径": "Path to a tar file in the workspace",
  "搜索名称、标签或 ID": "Search by name, tag or ID",
  "传输记录": "Transfers",
  "删除所选项目？": "Delete selected items?",
  "已达到搜索上限，可缩小搜索范围": "Search limit reached. Narrow your search.",
  "插入路径": "Insert path",
  "暂无传输记录": "No transfers",
  "更多操作": "More actions",
  "解压到…": "Extract to\u2026",
  "选择文件续传": "Choose file to resume",
  "搜索路径，默认当前目录": "Search path (current folder by default)",
  "文件名，支持 * 和 ?": "Filename, supports * and ?",
  "上一级": "Parent folder",
  "目录树": "Folder tree",
  "粘贴上传": "Paste to upload",
  "查找文件": "Search files",
  "下载所选": "Download selected",
  "删除所选": "Delete selected",
  "协议": "Protocol",
  "本地地址": "Local address",
  "进程": "Process",
  "端口或范围": "Port or range",
  "来源 IP / CIDR，留空为任意": "Source IP / CIDR (blank for any)",
  "SSH 监听端口": "SSH port",
};
