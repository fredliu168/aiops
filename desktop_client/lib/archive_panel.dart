part of 'main.dart';

/// 文件管理「解压到指定目录」：先选目录，再在目标主机后台解压并轮询进度。
Future<void> extractArchive({
  required ServerApi api,
  required BuildContext context,
  required String archivePath,
  required ValueChanged<String> notify,
  required Future<void> Function() refresh,
}) async {
  final name = archivePath.split('/').last;
  final options = await showMacDialog<_ExtractOptions>(
    context: context,
    builder: (ctx) => _ExtractTargetDialog(
      archivePath: archivePath,
      initialTarget: defaultExtractTarget(archivePath),
    ),
  );
  if (options == null) return;

  final request = ExtractRequest(
    id: _extractId(),
    archivePath: archivePath,
    targetPath: options.target,
    overwrite: options.overwrite,
  );

  ExtractProgress? result;
  try {
    final started =
        await api
                .call({'op': 'shell', 'command': request.startCommand})
                .timeout(const Duration(seconds: 30))
            as Map<String, dynamic>;
    final stdout = '${started['stdout'] ?? ''}';
    if (!stdout.contains('started')) {
      final stderr = '${started['stderr'] ?? ''}'.trim();
      throw StateError('无法在目标主机启动解压${stderr.isEmpty ? '' : '：$stderr'}');
    }
    if (!context.mounted) return;
    result = await showMacDialog<ExtractProgress>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) =>
          _ExtractProgressDialog(api: api, request: request, name: name),
    );
  } catch (error) {
    notify(error.toString().replaceFirst('Bad state: ', ''));
    return;
  }

  if (result == null) {
    notify('解压已在后台继续，稍后刷新文件列表查看结果');
    return;
  }
  if (result.ok) {
    final target = result.target.isEmpty ? options.target : result.target;
    final extra = result.skipped > 0 ? '，跳过 ${result.skipped} 个链接或特殊文件' : '';
    notify('已解压到 $target（${result.files} 个文件$extra）');
  } else {
    notify('解压失败：${result.message.isEmpty ? '未知错误' : result.message}');
  }
  try {
    await api.call({'op': 'shell', 'command': request.cleanupCommand});
  } catch (_) {
    // 清理失败只留下 /tmp 里的日志，不影响解压结果。
  }
  await refresh();
}

String _extractId() {
  final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final salt = Random().nextInt(1 << 30).toRadixString(36);
  return '${stamp}x$salt';
}

class _ExtractOptions {
  const _ExtractOptions(this.target, this.overwrite);
  final String target;
  final bool overwrite;
}

/// 选择解压目标目录。
class _ExtractTargetDialog extends StatefulWidget {
  const _ExtractTargetDialog({
    required this.archivePath,
    required this.initialTarget,
  });

  final String archivePath;
  final String initialTarget;

  @override
  State<_ExtractTargetDialog> createState() => _ExtractTargetDialogState();
}

class _ExtractTargetDialogState extends State<_ExtractTargetDialog> {
  late final _target = TextEditingController(text: widget.initialTarget);
  bool _overwrite = false;
  String? _error;

  @override
  void dispose() {
    _target.dispose();
    super.dispose();
  }

  void _submit() {
    var value = _target.text.trim();
    if (value.isEmpty) {
      setState(() => _error = '请填写目标目录');
      return;
    }
    if (!value.startsWith('/')) {
      setState(() => _error = '请填写绝对路径，例如 /data/backup');
      return;
    }
    if (value.contains('\n') || value.contains('\x00')) {
      setState(() => _error = '目标目录包含非法字符');
      return;
    }
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    if (value == '/') {
      setState(() => _error = '不能直接解压到根目录');
      return;
    }
    Navigator.pop(context, _ExtractOptions(value, _overwrite));
  }

  @override
  Widget build(BuildContext context) {
    return MacDialog(
      title: const _UiLabel('解压到指定目录'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _UiLabel('归档', style: TextStyle(color: muted, fontSize: 11)),
            const SizedBox(height: 2),
            // 这里的路径在整个对话框生命周期内不变，可以安全使用 SelectableText。
            SelectableText(
              widget.archivePath,
              maxLines: 2,
              style: const TextStyle(fontSize: 12.5),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _target,
              autofocus: true,
              decoration: InputDecoration(
                labelText: _ui(context,'目标目录（服务端绝对路径）'),
                hintText: '/data/backup',
                border: const OutlineInputBorder(),
                errorText: _error,
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 8),
            const _UiLabel(
              '目标目录不存在时会自动创建；单次最多写出 64 GiB，软链接和特殊文件会被跳过。',
              style: TextStyle(color: muted, fontSize: 11),
            ),
            CheckboxListTile(
              value: _overwrite,
              onChanged: (value) => setState(() => _overwrite = value ?? false),
              title: const _UiLabel(
                '覆盖目标目录里已存在的同名文件',
                style: TextStyle(fontSize: 13),
              ),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const _UiLabel('取消'),
        ),
        FilledButton(onPressed: _submit, child: const _UiLabel('开始解压')),
      ],
    );
  }
}

/// 轮询解压日志并显示进度，结束时随结果关闭。
class _ExtractProgressDialog extends StatefulWidget {
  const _ExtractProgressDialog({
    required this.api,
    required this.request,
    required this.name,
  });

  final ServerApi api;
  final ExtractRequest request;
  final String name;

  @override
  State<_ExtractProgressDialog> createState() => _ExtractProgressDialogState();
}

class _ExtractProgressDialogState extends State<_ExtractProgressDialog> {
  static const _pollInterval = Duration(seconds: 1);
  static const _silenceLimit = 90;

  final _started = DateTime.now();
  Timer? _timer;
  ExtractProgress? _progress;
  String? _error;
  int _seconds = 0;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    _poll();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _poll() async {
    if (_closed || !mounted) return;
    try {
      final result =
          await widget.api
                  .call({'op': 'shell', 'command': widget.request.pollCommand})
                  .timeout(const Duration(seconds: 20))
              as Map<String, dynamic>;
      if (_closed || !mounted) return;
      final progress = parseExtractLog('${result['stdout'] ?? ''}');
      final seconds = DateTime.now().difference(_started).inSeconds;
      if (progress == null) {
        if (seconds > _silenceLimit) {
          setState(() => _error = '解压任务没有任何输出，请确认服务端装有 python3。');
          return;
        }
        setState(() => _seconds = seconds);
      } else {
        setState(() {
          _progress = progress;
          _seconds = seconds;
        });
        if (progress.done) {
          _finish(progress);
          return;
        }
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
    if (!_closed && mounted) {
      _timer = Timer(_pollInterval, _poll);
    }
  }

  void _finish(ExtractProgress? result) {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    Navigator.of(context).pop(result);
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final done = progress?.done ?? false;
    final ok = progress?.ok ?? false;
    return MacDialog(
      title: Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: done
                ? Icon(
                    ok ? Icons.check_circle : Icons.error_outline,
                    size: 18,
                    color: ok ? green : const Color(0xFFD64545),
                  )
                : const CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              done ? (ok ? '解压完成' : '解压失败') : '正在解压 ${widget.name}',
              style: const TextStyle(fontSize: 16),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_error != null)
              Text(
                _error!,
                style: const TextStyle(color: Color(0xFFB4462F), fontSize: 12),
              )
            else if (progress == null)
              Text(
                '正在等待服务端输出…（$_seconds 秒）',
                style: const TextStyle(color: muted, fontSize: 12),
              )
            else ...[
              Text(
                done && !ok
                    ? (progress.message.isEmpty ? '未知错误' : progress.message)
                    : done
                    ? '目标：${progress.target.isEmpty ? '—' : progress.target}'
                    : '已解压 ${progress.files} 个文件 · ${formatBytes(progress.bytes)} · $_seconds 秒',
                style: TextStyle(
                  fontSize: 12.5,
                  color: done && !ok
                      ? const Color(0xFFB4462F)
                      : const Color(0xFF172039),
                ),
              ),
              if (done && ok) ...[
                const SizedBox(height: 6),
                Text(
                  '${progress.files} 个文件 · ${formatBytes(progress.bytes)}'
                  '${progress.skipped > 0 ? ' · 跳过 ${progress.skipped} 个链接或特殊文件' : ''}',
                  style: const TextStyle(color: muted, fontSize: 11),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => _finish(null),
          child: Text(done ? '关闭' : '后台运行并关闭'),
        ),
      ],
    );
  }
}
