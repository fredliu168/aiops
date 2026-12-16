part of 'main.dart';

class _ServerDialog extends StatefulWidget {
  const _ServerDialog({
    required this.existing,
    required this.initialKey,
    required this.isDuplicate,
    required this.saveKey,
  });

  final ServerProfile? existing;
  final String? initialKey;
  final bool Function(String origin) isDuplicate;
  final Future<void> Function(ServerProfile profile, String key) saveKey;

  @override
  State<_ServerDialog> createState() => _ServerDialogState();
}

class _ServerDialogState extends State<_ServerDialog> {
  late final name = TextEditingController(text: widget.existing?.name);
  late final address = TextEditingController(text: widget.existing?.origin);
  late final secret = TextEditingController(text: widget.initialKey);
  late bool remember = widget.existing?.rememberSecret ?? false;
  late bool allowInvalid = widget.existing?.allowInvalidCertificate ?? false;
  late String caPath = widget.existing?.caCertPath ?? '';
  late String caData = widget.existing?.caData ?? '';
  bool expanded = false;
  bool saving = false;
  String? addressError, keyError, certificateError, saveError;
  final addressField = GlobalKey();
  final secretField = GlobalKey();
  final saveMessage = GlobalKey();

  // The buttons stay visible even when the field that failed validation is off screen.
  void reveal(GlobalKey target) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final field = target.currentContext;
      if (field != null) {
        Scrollable.ensureVisible(
          field,
          alignment: .5,
          duration: const Duration(milliseconds: 180),
        );
      }
    });
  }

  void rejectAddress(String message) {
    setState(() => addressError = message);
    reveal(addressField);
  }

  @override
  void dispose() {
    name.dispose();
    address.dispose();
    secret.dispose();
    super.dispose();
  }

  Future<void> chooseCertificate() async {
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const ['pem', 'crt', 'cer'],
      );
      if (file == null || !mounted) return;
      final bytes = await file.readAsBytes();
      SecurityContext().setTrustedCertificatesBytes(bytes);
      if (!mounted) return;
      setState(() {
        caPath = file.name;
        caData = base64Encode(bytes);
        certificateError = null;
      });
    } catch (error) {
      if (mounted) {
        setState(() => certificateError = "${_ui(context, '证书导入失败')}：$error");
      }
    }
  }

  Future<void> save() async {
    if (saving) return;
    final uri = Uri.tryParse(address.text.trim());
    final key = secret.text.trim();
    if (uri == null ||
        !{'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port < 1 ||
        uri.port > 65535) {
      rejectAddress('请填写完整的服务器 URL，例如 https://example.com:9100/path');
      return;
    }
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(key)) {
      setState(() => keyError = '连接密钥必须是 64 位十六进制字符');
      reveal(secretField);
      return;
    }
    if (uri.scheme == 'http' &&
        uri.host != 'localhost' &&
        InternetAddress.tryParse(uri.host)?.isLoopback != true) {
      rejectAddress('HTTP 仅允许用于本机 SSH 隧道，远程服务器请使用 HTTPS');
      return;
    }
    final origin = uri.toString().replaceFirst(RegExp(r'/+$'), '');
    if (widget.isDuplicate(origin)) {
      rejectAddress('这台服务器已经添加');
      return;
    }
    final profile = ServerProfile(
      id:
          widget.existing?.id ??
          DateTime.now().microsecondsSinceEpoch.toString(),
      name: name.text.trim(),
      origin: origin,
      caCertPath: caPath,
      caData: caData,
      allowInvalidCertificate: allowInvalid,
      rememberSecret: remember,
    );
    setState(() {
      saving = true;
      saveError = null;
    });
    try {
      await widget.saveKey(profile, key);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        saving = false;
        saveError = '${_ui(context, '更新本机安全存储失败')}：$error';
      });
      reveal(saveMessage);
      return;
    }
    if (mounted) Navigator.pop(context, profile);
  }

  @override
  Widget build(BuildContext context) {
    final theme = _macPanelTheme(Theme.of(context));
    final colors = theme.colorScheme;
    final secondary = TextStyle(
      fontSize: 12,
      color: colors.onSurfaceVariant,
      height: 1.4,
    );
    final text = theme.textTheme.bodyMedium!.copyWith(
      fontSize: 13,
      color: colors.onSurface,
      height: 1.35,
      letterSpacing: 0,
    );
    final focusKey = widget.existing != null && widget.initialKey == null;
    final button = TextButton.styleFrom(
      minimumSize: const Size(76, 29),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
      backgroundColor: colors.surfaceContainerLow,
      foregroundColor: colors.onSurface,
      side: BorderSide(color: colors.onSurface.withValues(alpha: .15)),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      textStyle: text,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
    );

    Widget check(String label, bool value, ValueChanged<bool> change) =>
        MergeSemantics(
          child: Row(
            children: [
              CupertinoCheckbox(
                value: value,
                tapTargetSize: const Size.square(16),
                activeColor: colors.primary,
                onChanged: (next) => change(next!),
              ),
              Flexible(
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => change(!value),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(7, 4, 0, 4),
                      child: _UiLabel(label, style: text),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );

    Widget connectionFields(BoxConstraints bounds) {
      final stacked =
          bounds.maxWidth < 340 ||
          MediaQuery.textScalerOf(context).scale(13) > 16;
      final labelWidth = _english(context) ? 116.0 : 92.0;
      Widget field(
        String label,
        String hint,
        TextEditingController controller, {
        String? error,
        Key? fieldKey,
      }) {
        final border = OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(
            color: colors.onSurface.withValues(alpha: .20),
          ),
        );
        final input = Semantics(
          key: fieldKey,
          label: _ui(context, label),
          child: ClipboardTextField(
            controller: controller,
            style: text,
            autofocus: focusKey ? controller == secret : controller == name,
            obscureText: controller == secret,
            keyboardType: controller == address ? TextInputType.url : null,
            maxLines: controller == address ? 3 : 1,
            onChanged: (_) {
              if (error == null) return;
              setState(() {
                if (controller == address) addressError = null;
                if (controller == secret) keyError = null;
              });
            },
            decoration: InputDecoration(
              hintText: _ui(context, hint),
              hintStyle: text.copyWith(
                color: colors.onSurface.withValues(alpha: .48),
              ),
              errorText: error == null ? null : _ui(context, error),
              errorMaxLines: 4,
              isDense: true,
              filled: true,
              fillColor: colors.surface,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 9,
                vertical: 7,
              ),
              border: border,
              enabledBorder: border,
              focusedBorder: border.copyWith(
                borderSide: BorderSide(color: colors.primary, width: 2),
              ),
            ),
          ),
        );
        final caption = ExcludeSemantics(child: _UiLabel(label, style: text));
        if (stacked) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [caption, const SizedBox(height: 4), input],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: labelWidth,
              child: Padding(
                padding: const EdgeInsets.only(top: 7, right: 12),
                child: Align(alignment: Alignment.centerRight, child: caption),
              ),
            ),
            Expanded(child: input),
          ],
        );
      }

      return Column(
        children: [
          field('服务器名称', '例如：华东生产集群', name),
          const SizedBox(height: 10),
          field(
            '服务器 URL',
            'https://example.com:9100/path',
            address,
            fieldKey: addressField,
            error: addressError,
          ),
          const SizedBox(height: 10),
          field(
            '连接密钥',
            '64 位十六进制密钥',
            secret,
            fieldKey: secretField,
            error: keyError,
          ),
          const SizedBox(height: 6),
          Padding(
            padding: EdgeInsets.only(left: stacked ? 0 : labelWidth),
            child: check(
              '在本机安全存储中保存密钥',
              remember,
              (v) => setState(() => remember = v),
            ),
          ),
        ],
      );
    }

    final filename = caPath.split(Platform.pathSeparator).last;
    Widget tlsDisclosure() => Semantics(
      expanded: expanded,
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: () => setState(() => expanded = !expanded),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(
            children: [
              AnimatedRotation(
                turns: expanded ? .25 : 0,
                duration: const Duration(milliseconds: 140),
                child: Icon(
                  Icons.arrow_right_rounded,
                  size: 21,
                  color: colors.onSurfaceVariant,
                ),
              ),
              Flexible(
                child: _UiLabel(
                  '高级 TLS 设置（可选）',
                  style: text.copyWith(fontWeight: FontWeight.w500),
                ),
              ),
              if (!expanded && (allowInvalid || filename.isNotEmpty)) ...[
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    allowInvalid ? _ui(context, '忽略 HTTPS 证书验证') : filename,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: secondary.copyWith(
                      color: allowInvalid ? colors.error : null,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    Widget tlsSettings() => Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 4, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TextButton(
                onPressed: chooseCertificate,
                style: button,
                child: _UiLabel(caPath.isEmpty ? '选择 CA 根证书' : '更换 CA 根证书'),
              ),
              Text(
                filename.isEmpty
                    ? _ui(context, '私有 CA 服务器可添加 PEM 根证书')
                    : filename,
                style: secondary,
              ),
            ],
          ),
          if (certificateError != null)
            Text(
              certificateError!,
              style: secondary.copyWith(color: colors.error),
            ),
          const SizedBox(height: 6),
          if (!allowInvalid)
            _UiLabel('证书仅用于本机验证服务器身份，客户端仍会严格校验 TLS。', style: secondary),
          const SizedBox(height: 10),
          check(
            '忽略 HTTPS 证书验证',
            allowInvalid,
            (v) => setState(() => allowInvalid = v),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 22),
            child: _UiLabel(
              '仅用于可信网络中的临时排障；连接可能遭到中间人攻击。',
              style: allowInvalid
                  ? secondary.copyWith(color: colors.error)
                  : secondary,
            ),
          ),
        ],
      ),
    );

    return Theme(
      data: theme,
      child: PopScope(
        canPop: !saving,
        child: MacDialog(
          width: 510,
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset(
                'assets/macos-icons/servers.png',
                width: 20,
                height: 20,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: _UiLabel(widget.existing == null ? '添加服务器' : '编辑服务器'),
              ),
            ],
          ),
          content: AbsorbPointer(
            absorbing: saving,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: LayoutBuilder(
                    builder: (_, bounds) => connectionFields(bounds),
                  ),
                ),
                const SizedBox(height: 10),
                tlsDisclosure(),
                if (expanded) tlsSettings(),
                if (saveError != null)
                  Text(
                    saveError!,
                    key: saveMessage,
                    style: secondary.copyWith(color: colors.error),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              style: button,
              onPressed: saving ? null : () => Navigator.pop(context),
              child: const _UiLabel('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colors.primary,
                foregroundColor: Colors.white,
                minimumSize: const Size(88, 29),
                visualDensity: VisualDensity.standard,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: saving ? null : save,
              child: const _UiLabel('保存服务器'),
            ),
          ],
        ),
      ),
    );
  }
}
