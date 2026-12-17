part of 'main.dart';

// Keep live API clients separate from saved credentials. An offline demo has
// no endpoint, and is only available before connecting to a real server.
class _ServerSession {
  _ServerSession({
    required this.api,
    required this.initial,
    required this.address,
    required this.name,
  });

  final ServerApi? api;
  final Json? initial;
  final String address, name;
  final routes = GlobalKey<NavigatorState>();
  String get endpoint {
    if (api == null) return name;
    final uri = Uri.parse(address);
    return '${uri.authority}${uri.path}';
  }

  String get label => name.isEmpty ? endpoint : name;
}

class _ServerPicker extends StatefulWidget {
  const _ServerPicker({
    required this.sessions,
    required this.active,
    required this.store,
    required this.onSelect,
    required this.onForm,
    required this.onRemoved,
  });

  final List<_ServerSession> sessions;
  final _ServerSession? active;
  final ServerProfileStore store;
  final ValueChanged<_ServerSession> onSelect;
  final ValueChanged<ServerProfile?> onForm;
  final ValueChanged<ServerProfile> onRemoved;

  @override
  State<_ServerPicker> createState() => _ServerPickerState();
}

class _ServerPickerState extends State<_ServerPicker> {
  final _profiles = <String, ServerProfile>{};
  bool loading = true, removing = false;
  String error = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final saved = await widget.store.load();
      if (!mounted) return;
      for (final profile in saved) {
        _profiles[profile.address] = profile;
      }
    } catch (_) {
      error = '无法读取已保存的服务器，仍可临时连接。';
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _forget(ServerProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除已保存的服务器？'),
        content: Text(
          '${profile.label}\n${profile.address}\n\n将从本机删除地址和密钥。已建立的连接会继续保留。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(
              '移除',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() {
      removing = true;
      error = '';
    });
    final onRemoved = widget.onRemoved;
    try {
      await widget.store.remove(profile.address);
      onRemoved(profile);
      if (!mounted) return;
      _profiles.remove(profile.address);
    } catch (_) {
      error = '本机安全存储不可用，移除失败。';
    } finally {
      if (mounted) setState(() => removing = false);
    }
  }

  Widget? _forgetButton(String address) {
    final profile = _profiles[address];
    if (profile == null) return null;
    return IconButton(
      tooltip: '移除已保存的服务器',
      onPressed: removing ? null : () => _forget(profile),
      icon: const Icon(Icons.delete_outline),
    );
  }

  void _openForm(ServerProfile? profile) {
    Navigator.pop(context);
    widget.onForm(profile);
  }

  @override
  Widget build(BuildContext context) {
    final connected = {for (final session in widget.sessions) session.address};
    final saved = _profiles.values.where(
      (profile) => !connected.contains(profile.address),
    );
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .75,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
              child: Text(
                widget.sessions.isEmpty ? '我的服务器' : '切换服务器',
                style: heading,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.add_circle_outline, color: blue),
              title: const Text('添加服务器', style: TextStyle(color: blue)),
              enabled: !removing,
              onTap: () => _openForm(null),
            ),
            if (connected.isNotEmpty) ...[
              const Divider(),
              const _ServerSection('已连接'),
              for (final session in widget.sessions)
                ListTile(
                  selected: session == widget.active,
                  leading: Icon(
                    session == widget.active
                        ? Icons.check_circle
                        : Icons.dns_outlined,
                  ),
                  title: Text(session.label),
                  subtitle: Text(session.address),
                  trailing: _forgetButton(session.address),
                  enabled: !removing,
                  onTap: () {
                    Navigator.pop(context);
                    widget.onSelect(session);
                  },
                ),
            ],
            if (loading || removing) const LinearProgressIndicator(),
            if (error.isNotEmpty)
              Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (saved.isNotEmpty) ...[
              const Divider(),
              const _ServerSection('已保存'),
              for (final profile in saved)
                ListTile(
                  leading: const Icon(Icons.dns_outlined),
                  title: Text(profile.label),
                  subtitle: Text(profile.address),
                  trailing: _forgetButton(profile.address),
                  enabled: !removing,
                  onTap: () => _openForm(profile),
                ),
            ] else if (connected.isEmpty && !loading && error.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('连接时勾选「保存到本机」，下次就能在这里选择服务器。'),
              ),
          ],
        ),
      ),
    );
  }
}

class _ServerSection extends StatelessWidget {
  const _ServerSection(this.title);
  final String title;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    child: Text(title, style: Theme.of(context).textTheme.labelMedium),
  );
}
