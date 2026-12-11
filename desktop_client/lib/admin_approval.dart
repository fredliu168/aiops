part of 'main.dart';

/// Returns the server approval for the exact operation displayed to the user.
Future<Map<String, dynamic>?> confirmAdministratorOperation(
  BuildContext context,
  ServerApi api,
  Map<String, Object?> operation,
) {
  final snapshot = Map<String, Object?>.from(
    jsonDecode(jsonEncode(operation)) as Map,
  );
  return showMacDialog<Map<String, dynamic>>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _AdministratorApproval(api: api, operation: snapshot),
  );
}

class _AdministratorApproval extends StatefulWidget {
  const _AdministratorApproval({required this.api, required this.operation});
  final ServerApi api;
  final Map<String, Object?> operation;

  @override
  State<_AdministratorApproval> createState() => _AdministratorApprovalState();
}

class _AdministratorApprovalState extends State<_AdministratorApproval> {
  final password = TextEditingController();
  bool busy = false;
  String? error;

  @override
  void dispose() {
    password.dispose();
    super.dispose();
  }

  Future<void> approve() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final approval = await widget.api.approveAdministratorOperation(
        widget.operation,
        password.text,
      );
      password.clear();
      if (mounted) Navigator.pop(context, approval);
    } catch (failure) {
      password.clear();
      if (mounted)
        setState(() {
          busy = false;
          error = failure.toString().replaceFirst('Bad state: ', '');
        });
    }
  }

  @override
  Widget build(BuildContext context) => MacDialog(
    title: const Text('确认管理员操作'),
    content: SizedBox(
      width: 540,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.api.profile.origin),
            Text('管理员 ${widget.api.adminUsername ?? "未登录"}'),
            const SizedBox(height: 12),
            SelectableText(
              const JsonEncoder.withIndent('  ').convert(widget.operation),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: password,
              enabled: !busy,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: '重新输入管理员密码'),
              onSubmitted: (_) => approve(),
            ),
            if (error != null) Text(error!),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: busy ? null : approve,
        child: Text(busy ? '认证中…' : '批准本次操作'),
      ),
    ],
  );
}
