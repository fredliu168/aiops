part of 'main.dart';

Widget _desktopControls(
  RemoteDesktopSession session, {
  required bool full,
  required VoidCallback toggle,
  required VoidCallback exit,
  bool onDark = false,
}) => DesktopControls(
  settings: session.protocol.native ? session._settings : null,
  onApply: session.changeMacSettings,
  onFiles: session.native?.fileClipboard == true
      ? (upload) => session.native?.transferFiles(upload: upload)
      : null,
  fullscreen: full,
  onToggle: toggle,
  onExit: exit,
  onDark: onDark,
);

class DesktopControls extends StatelessWidget {
  const DesktopControls({
    super.key,
    required this.settings,
    required this.onApply,
    required this.fullscreen,
    required this.onToggle,
    required this.onExit,
    this.onFiles,
    this.onDark = false,
  });
  final ValueChanged<bool>? onFiles;
  final MacDesktopSettings? settings;
  final Future<void> Function(MacDesktopSettings) onApply;
  final bool fullscreen, onDark;
  final VoidCallback onToggle, onExit;

  Future<void> _show(BuildContext context, bool en) async {
    final box = context.findRenderObject() as RenderBox;
    final anchor = box.localToGlobal(box.size.bottomRight(Offset.zero));
    final initial = settings;
    var resolution = _macDesktopResolutions.indexWhere(
      (r) => r.width == initial?.width && r.height == initial?.height,
    );
    var fps = initial?.fps;
    var busy = false;
    String? error;
    // Keep the menu on the root navigator when the full-screen bar auto-hides.
    final action = await showDialog<VoidCallback>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final size = MediaQuery.sizeOf(ctx);
          final width = min(294.0, size.width - 16);
          final top = min(
            anchor.dy + 4,
            max(8.0, size.height - (onFiles == null ? 310 : 400)),
          );
          final left = (anchor.dx - width)
              .clamp(8.0, size.width - width - 8)
              .toDouble();
          final preset = resolution < 0
              ? null
              : _macDesktopResolutions[resolution];
          final selected = preset == null || fps == null
              ? null
              : MacDesktopSettings(
                  width: preset.width,
                  height: preset.height,
                  fps: fps!,
                );
          final theme = Theme.of(ctx);
          Widget command(
            IconData icon,
            String title,
            VoidCallback callback, {
            Color? color,
          }) => TextButton.icon(
            style: TextButton.styleFrom(
              alignment: Alignment.centerLeft,
              foregroundColor: color ?? theme.colorScheme.onSurface,
              minimumSize: const Size.fromHeight(36),
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: busy ? null : () => Navigator.pop(ctx, callback),
            icon: Icon(icon, size: 18),
            label: Text(title),
          );
          return Stack(
            children: [
              Positioned(
                left: left,
                top: top,
                width: width,
                child: Material(
                  elevation: 10,
                  borderRadius: BorderRadius.circular(14),
                  color: theme.colorScheme.surface,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: size.height - top - 8,
                    ),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(9),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (initial != null) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(9, 6, 9, 10),
                              child: Text(
                                en ? 'Picture' : '画面',
                                style: theme.textTheme.titleSmall,
                              ),
                            ),
                            DropdownButtonFormField<int>(
                              key: const ValueKey('desktop-resolution'),
                              initialValue: resolution < 0 ? null : resolution,
                              isExpanded: true,
                              decoration: InputDecoration(
                                isDense: true,
                                labelText: en ? 'Resolution' : '分辨率',
                                prefixIcon: const Icon(
                                  Icons.photo_outlined,
                                  size: 18,
                                ),
                              ),
                              items: [
                                for (final (i, r)
                                    in _macDesktopResolutions.indexed)
                                  DropdownMenuItem(
                                    value: i,
                                    child: Text(
                                      _macResolutionLabel(r, en),
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ),
                              ],
                              onChanged: busy
                                  ? null
                                  : (value) {
                                      if (value != null) {
                                        update(() => resolution = value);
                                      }
                                    },
                            ),
                            const SizedBox(height: 10),
                            DropdownButtonFormField<int>(
                              key: const ValueKey('desktop-framerate'),
                              initialValue: fps,
                              isExpanded: true,
                              decoration: InputDecoration(
                                isDense: true,
                                labelText: en ? 'Frame rate' : '帧率',
                                prefixIcon: const Icon(Icons.speed, size: 18),
                              ),
                              items: [
                                for (final value in _macDesktopFpsOptions)
                                  DropdownMenuItem(
                                    value: value,
                                    child: Text(
                                      '$value FPS',
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                  ),
                              ],
                              onChanged: busy
                                  ? null
                                  : (value) => update(() => fps = value),
                            ),
                            if (error != null)
                              Padding(
                                padding: const EdgeInsets.all(6),
                                child: Text(
                                  error!,
                                  style: TextStyle(
                                    color: theme.colorScheme.error,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            const SizedBox(height: 8),
                            FilledButton(
                              onPressed:
                                  busy ||
                                      selected == null ||
                                      selected == initial
                                  ? null
                                  : () async {
                                      update(() {
                                        busy = true;
                                        error = null;
                                      });
                                      try {
                                        await onApply(selected);
                                        if (ctx.mounted &&
                                            ModalRoute.of(ctx)?.isCurrent ==
                                                true) {
                                          Navigator.pop(ctx);
                                        }
                                      } catch (e) {
                                        if (ctx.mounted) {
                                          update(() {
                                            busy = false;
                                            error = e.toString().replaceFirst(
                                              'Bad state: ',
                                              '',
                                            );
                                          });
                                        }
                                      }
                                    },
                              child: Text(
                                busy
                                    ? (en ? 'Switching…' : '切换中…')
                                    : (en ? 'Apply' : '应用'),
                              ),
                            ),
                            const Divider(height: 16),
                          ],
                          if (onFiles != null) ...[
                            command(
                              Icons.file_download_outlined,
                              en
                                  ? 'Copy remote files to this computer'
                                  : '复制远端文件到本机',
                              () => onFiles!(false),
                            ),
                            command(
                              Icons.file_upload_outlined,
                              en ? 'Paste local files on Mac' : '粘贴本机文件到远端',
                              () => onFiles!(true),
                            ),
                            const Divider(height: 16),
                          ],
                          command(
                            fullscreen
                                ? Icons.fullscreen_exit
                                : Icons.fullscreen,
                            fullscreen
                                ? (en ? 'Exit full screen' : '退出全屏')
                                : (en ? 'Enter full screen' : '进入全屏'),
                            onToggle,
                          ),
                          command(
                            Icons.logout_rounded,
                            en ? 'End session' : '退出控制',
                            onExit,
                            color: theme.colorScheme.error,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
    action?.call();
  }

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    return TextButton.icon(
      style: TextButton.styleFrom(
        foregroundColor: onDark
            ? Colors.white
            : Theme.of(context).colorScheme.onSurface,
        backgroundColor:
            (onDark ? Colors.white : Theme.of(context).colorScheme.onSurface)
                .withValues(alpha: .08),
        padding: const EdgeInsets.symmetric(horizontal: 9),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
      ),
      onPressed: () => _show(context, en),
      icon: const Icon(Icons.tune_rounded, size: 17),
      label: Text(
        en ? 'Controls' : '控制中心',
        style: const TextStyle(fontSize: 13),
      ),
    );
  }
}
