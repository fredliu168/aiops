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

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({
    required this.server,
    required this.version,
    this.api,
  });
  final ServerProfile? server;
  final String? version;
  final ServerApi? api;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  bool zoomed = false;
  bool general = false;
  Offset offset = Offset.zero;

  @override
  Widget build(BuildContext context) {
    final app = context.findAncestorStateOfType<_AppState>()!;
    final appearance = _Appearance.of(context)!;
    final night = Theme.of(context).brightness == Brightness.dark;
    final size = MediaQuery.sizeOf(context);
    final width = min(zoomed ? 860.0 : 680.0, size.width - 48);
    final height = min(zoomed ? 660.0 : 556.0, size.height - 48);
    final dx = (size.width - width) / 2 - 8;
    final dy = (size.height - height) / 2 - 8;
    Offset constrain(Offset value) =>
        Offset(value.dx.clamp(-dx, dx), value.dy.clamp(-dy, dy));
    void close() => Navigator.pop(context);
    void zoom() => setState(() {
      zoomed = !zoomed;
      offset = Offset.zero;
    });
    return Stack(
      fit: StackFit.expand,
      children: [
        if (!general)
          IgnorePointer(
            child: RepaintBoundary(
              child: _DesktopWallpaper(path: appearance.wallpaper),
            ),
          ),
        Center(
          child: Transform.translate(
            offset: constrain(offset),
            child: Material(
              color: night ? const Color(0xff242427) : Colors.white,
              elevation: 22,
              shadowColor: const Color(0x66303850),
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(13),
                side: BorderSide(color: night ? Colors.white24 : Colors.white),
              ),
              child: SizedBox(
                width: width,
                height: height,
                child: Column(
                  children: [
                    GestureDetector(
                      onDoubleTap: zoom,
                      onPanUpdate: (e) =>
                          setState(() => offset = constrain(offset + e.delta)),
                      child: Container(
                        height: 44,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        decoration: BoxDecoration(
                          color: night
                              ? const Color(0xff303034)
                              : const Color(0xffefeff0),
                          border: const Border(
                            bottom: BorderSide(color: Color(0x14000000)),
                          ),
                        ),
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            Align(
                              alignment: Alignment.centerLeft,
                              child: _TrafficLights(
                                dots: [
                                  _TrafficDot(
                                    label: _ui(context, '关闭'),
                                    color: const Color(0xffff6059),
                                    glyph: '×',
                                    action: close,
                                  ),
                                  _TrafficDot(
                                    label: _ui(context, '最小化'),
                                    color: const Color(0xffffbd2e),
                                    glyph: '−',
                                    action: close,
                                  ),
                                  _TrafficDot(
                                    label: _ui(
                                      context,
                                      zoomed ? '还原窗口' : '最大化',
                                    ),
                                    color: const Color(0xff28c840),
                                    glyph: '+',
                                    action: zoom,
                                  ),
                                ],
                              ),
                            ),
                            _UiLabel(
                              '设置',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: night
                                    ? Colors.white70
                                    : const Color(0xff595960),
                              ),
                            ),
                            Align(
                              alignment: Alignment.centerRight,
                              child: TextButton(
                                onPressed: close,
                                child: const _UiLabel('完成'),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Expanded(
                      child: SingleChildScrollView(
                        key: ValueKey(general),
                        padding: EdgeInsets.fromLTRB(
                          width < 540 ? 18 : 36,
                          28,
                          width < 540 ? 18 : 36,
                          12,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _UiLabel(
                              general ? '通用设置' : '桌面与外观',
                              style: const TextStyle(
                                fontSize: 23,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (general)
                              ..._generalSettings(app)
                            else
                              ..._appearanceSettings(app, appearance),
                          ],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(28, 0, 28, 20),
                      child: Row(
                        children: [
                          TextButton.icon(
                            onPressed: () => setState(() => general = !general),
                            icon: Icon(
                              general
                                  ? Icons.arrow_back_ios_new
                                  : Icons.tune_rounded,
                              size: 15,
                            ),
                            label: _UiLabel(general ? '桌面与外观' : '通用设置'),
                          ),
                          const Spacer(),
                          if (!general)
                            Flexible(
                              child: TextButton(
                                onPressed:
                                    widget.api == null || widget.server == null
                                    ? () => setState(() => general = true)
                                    : _openMcp,
                                child: const _UiLabel('AI 访问密钥（MCP）'),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  void _openMcp() => showMacDialog<void>(
    context: context,
    builder: (_) => McpAccessDialog(server: widget.server!, api: widget.api!),
  );

  List<Widget> _appearanceSettings(_AppState app, _Appearance appearance) {
    final selected = appearance.wallpaper ?? _defaultWallpaper;
    final custom = !_wallpapers.containsKey(selected);
    const heading = TextStyle(fontWeight: FontWeight.w600, fontSize: 13);
    final secondary = TextStyle(
      color: Theme.of(context).brightness == Brightness.dark
          ? Colors.white60
          : const Color(0xff71717a),
      fontSize: 11.5,
    );
    const divider = Divider(height: 1, thickness: 1, color: Color(0x20808088));
    return [
      const SizedBox(height: 8),
      _UiLabel(
        appearance.desktop ? '选择壁纸与窗口外观。' : '选择壁纸后将切换到桌面样式。',
        style: secondary.copyWith(fontSize: 13),
      ),
      const SizedBox(height: 16),
      Row(
        children: [
          const _UiLabel('壁纸', style: heading),
          const Spacer(),
          TextButton.icon(
            onPressed: app.chooseWallpaper,
            icon: const Icon(Icons.add, size: 15),
            label: const _UiLabel('选择图片…'),
          ),
        ],
      ),
      const SizedBox(height: 4),
      SizedBox(
        height: 96,
        child: Row(
          children: [
            for (final entry in {
              ..._wallpapers,
              if (custom) selected: '自定义',
            }.entries) ...[
              if (entry.key != _wallpapers.keys.first)
                const SizedBox(width: 12),
              Expanded(
                child: _WallpaperChoice(
                  id: entry.key,
                  label: entry.value,
                  selected: selected == entry.key,
                  onTap: () => app.selectWallpaper(entry.key),
                ),
              ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 22),
      divider,
      SizedBox(
        height: 76,
        child: Row(
          children: [
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _UiLabel('深色窗口', style: heading),
                  const SizedBox(height: 5),
                  _UiLabel('在本机保存外观偏好', style: secondary),
                ],
              ),
            ),
            Semantics(
              label: _ui(context, '深色窗口'),
              child: Switch.adaptive(
                value: app.dark,
                onChanged: (value) => app.changeAppearance(night: value),
                activeTrackColor: const Color(0xff347ff0),
              ),
            ),
          ],
        ),
      ),
      divider,
      SizedBox(
        height: 76,
        child: Row(
          children: [
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _UiLabel('还原外观', style: heading),
                  const SizedBox(height: 5),
                  _UiLabel('恢复默认壁纸和浅色窗口', style: secondary),
                ],
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.onSurface
                    .withValues(alpha: .055),
                foregroundColor: Theme.of(context).colorScheme.onSurface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
              onPressed: () {
                app.resetWallpaper();
                app.changeAppearance(night: false);
              },
              child: const _UiLabel('恢复默认'),
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _generalSettings(_AppState app) {
    final en = _english(context);
    final server = widget.server;
    final version = widget.version;
    final api = widget.api;
    return [
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.dns_outlined),
        title: const _UiLabel('服务端版本'),
        subtitle: Text(
          server == null
              ? _ui(context, '请先连接服务器')
              : '${server.name.isEmpty ? server.origin : server.name} · ${version ?? _ui(context, '当前服务端未提供版本信息')}',
        ),
      ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.smart_toy_outlined),
        title: const _UiLabel('AI 访问密钥（MCP）'),
        subtitle: Text(
          server == null
              ? _ui(context, '连接服务器后可配置 AI 访问密钥')
              : _ui(context, '允许 AI 通过密钥上传下载文件、执行命令和控制容器'),
        ),
        trailing: server == null
            ? null
            : const Icon(Icons.chevron_right, size: 20),
        onTap: server == null || api == null ? null : _openMcp,
      ),
      const Divider(),
      const _UiLabel('界面样式'),
      const SizedBox(height: 8),
      SegmentedButton<bool>(
        segments: const [
          ButtonSegment(
            value: false,
            icon: Icon(Icons.dashboard_outlined),
            label: _UiLabel('现有样式'),
          ),
          ButtonSegment(
            value: true,
            icon: Icon(Icons.desktop_mac_outlined),
            label: _UiLabel('桌面样式'),
          ),
        ],
        selected: {app.desktop},
        onSelectionChanged: (s) => app.changeAppearance(desktopStyle: s.first),
      ),
      const SizedBox(height: 18),
      const _UiLabel('界面语言'),
      const SizedBox(height: 8),
      SegmentedButton<String>(
        segments: const [
          ButtonSegment(value: 'zh', label: Text('中文')),
          ButtonSegment(value: 'en', label: Text('English')),
        ],
        selected: {en ? 'en' : 'zh'},
        onSelectionChanged: (s) => app.changeAppearance(locale: s.first),
      ),
      const SizedBox(height: 18),
    ];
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
                colors: [Colors.transparent, Color(0x66000000)],
                stops: [.5, 1],
              ),
            ),
          ),
          Positioned(
            left: 11,
            bottom: 9,
            right: 9,
            child: Text(
              _ui(context, label),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Material(
            type: MaterialType.transparency,
            child: InkWell(onTap: onTap),
          ),
          if (selected)
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xff368aef), width: 3),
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
  '窗口': 'Window',
  '帮助': 'Help',
  '设置': 'Settings',
  '桌面与外观': 'Desktop & Appearance',
  '通用设置': 'General',
  '选择壁纸与窗口外观。': 'Choose a wallpaper and window appearance.',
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
  '浏览器': 'Browser',
  '关于': 'About',
  '使用帮助': 'User guide',
  '复制到本机': 'Copy to local clipboard',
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
  '管理员会话已失效，已切换为普通用户。': 'Administrator session expired. You are now a regular user.',
  '已切换为普通用户，服务端未确认注销。': 'Switched to regular user. The server did not confirm sign-out.',
  '我的服务器': 'My servers',
  '系统配置': 'System configuration',
  '文件管理': 'Files',
  '概览': 'Monitor',
  '容器与镜像': 'Containers & images',
  'Nginx 配置': 'Nginx configuration',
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
  '在本机安全存储中保存密钥': 'Remember key in secure storage',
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
  '选择文件': 'Choose files',
  '从服务器路径导入': 'Import from server path',
  '拖入镜像归档文件': 'Drop image archives here',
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
  '与 AI 对话': 'Chat with AI',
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
  "目标目录不存在时会自动创建；单次最多写出 4 GiB，软链接和特殊文件会被跳过。": "Missing folders are created automatically. Extraction is limited to 4 GiB and skips symlinks and special files.",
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
  "拖动文件路径到输入框；拖动文件到目录以上传":
      "Drag a path into the composer or drop files on a folder to upload.",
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
