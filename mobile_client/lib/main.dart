import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart' as xt;

import 'api.dart';
import 'login_draft.dart';
import 'network_traffic.dart';
import 'server_profiles.dart';

part 'server_picker.dart';
part 'monitor.dart';
part 'traffic_panel.dart';
part 'container_tile.dart';
part 'console.dart';
part 'terminal_page.dart';
part 'cinema.dart';

typedef Json = Map<String, dynamic>;
const navy = Color(0xff12243e),
    blue = Color(0xff255bee),
    green = Color(0xff057b65);
const gap = SizedBox(height: 16);
const heading = TextStyle(
  fontWeight: FontWeight.w700,
  fontSize: 19,
  color: navy,
);
void main() => runApp(const MobileApp());

class MobileApp extends StatelessWidget {
  const MobileApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: '星巡运维',
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: blue)
          .copyWith(primary: blue),
      scaffoldBackgroundColor: const Color(0xfff3f6fb),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xfff3f6fb),
        foregroundColor: navy,
        scrolledUnderElevation: 0,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide.none,
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(minimumSize: const Size(48, 52)),
      ),
    ),
    home: const Login(),
  );
}

class _AppLogo extends StatelessWidget {
  const _AppLogo(this.size);
  final double size;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: const Color(0xffd6ecff),
      borderRadius: BorderRadius.circular(size * .23),
    ),
    child: Image.asset('icon.png', width: size, height: size),
  );
}

class Login extends StatefulWidget {
  const Login({
    super.key,
    this.drafts = const LoginDraftStore(),
    this.profiles = const ServerProfileStore(),
    this.createApi = ServerApi.new,
  });
  final LoginDraftStore drafts;
  final ServerProfileStore profiles;
  final ServerApi Function(String, String, {bool allowInvalidCertificate})
  createApi;
  @override
  State<Login> createState() => _LoginState();
}

class _LoginState extends State<Login> with WidgetsBindingObserver {
  final address = TextEditingController(), secret = TextEditingController();
  final name = TextEditingController();
  final _sessions = <_ServerSession>[];
  _ServerSession? _active;
  ServerApi? _connecting;
  String? _loadedAddress;
  bool _remember = false;
  late final LoginDraftStore _store;
  Future<void> _pending = Future.value();
  LoginDraft? _snapshot;
  bool _interacted = false, _away = false;
  Uri? _httpsTarget;
  bool _allowInvalidCertificate = false;
  bool busy = false, hidden = true;
  String error = '', storageError = '';

  @override
  void initState() {
    super.initState();
    _store = widget.drafts;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      address.addListener(_updateHttpsTarget);
    }
    WidgetsBinding.instance.addObserver(this);
    _queue(() async {
      final draft = await _store.take();
      if (!mounted || _interacted || draft == null) return;
      if (!hidden) setState(() => hidden = true);
      address.text = draft.address;
      secret.text = draft.secret;
      if (_away) _saveSnapshot();
    });
  }

  // Serialize rapid background/foreground changes so a delayed write cannot
  // bring back a draft after a clear or a successful connection.
  void _queue(Future<void> Function() operation) {
    _pending = _pending.then((_) async {
      try {
        await operation();
        if (mounted && storageError.isNotEmpty) {
          setState(() => storageError = '');
        }
      } catch (_) {
        if (mounted) setState(() => storageError = '本机安全存储暂不可用，登录草稿可能无法恢复或清除。');
      }
    });
  }

  void _saveSnapshot() {
    if (address.text.isEmpty && secret.text.isEmpty) return;
    final draft = (address: address.text, secret: secret.text);
    _snapshot = draft;
    _queue(() => _store.save(draft));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _away = false;
      final draft = _snapshot;
      if (draft == null) return;
      _snapshot = null;
      if (address.text.isEmpty) address.text = draft.address;
      if (secret.text.isEmpty) secret.text = draft.secret;
      _queue(_store.clear);
    } else if (!_away) {
      _away = true;
      if (_active?.api == null && _loadedAddress == null) _saveSnapshot();
      if (!hidden) setState(() => hidden = true);
    }
  }

  void _onEdit(String _) {
    _interacted = true;
  }

  void _onAddressEdit(String value) {
    _interacted = true;
    if (_loadedAddress == null || value == _loadedAddress) return;
    // Never send a saved credential to an edited destination.
    _loadedAddress = null;
    secret.clear();
    name.clear();
    setState(() {
      _remember = false;
      hidden = true;
      error = '';
    });
  }

  // Controller updates also cover restoring a login draft. A TLS exception
  // never follows an edited target, including a change of port or URL prefix.
  void _updateHttpsTarget() {
    Uri? target;
    try {
      final uri = serverUri(address.text);
      if (uri.scheme == 'https') target = uri;
    } on FormatException {
      // Editing an incomplete URL disables the exception.
    }
    if (_httpsTarget == target) return;
    setState(() {
      _httpsTarget = target;
      _allowInvalidCertificate = false;
    });
  }

  void _clear() {
    _interacted = true;
    _snapshot = null;
    _loadedAddress = null;
    address.clear();
    name.clear();
    secret.clear();
    setState(() {
      _remember = false;
      _allowInvalidCertificate = false;
      hidden = true;
      error = '';
    });
    _queue(_store.clear);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connecting?.close();
    _connecting = null;
    for (final session in _sessions) {
      session.api?.close();
    }
    address.dispose();
    name.dispose();
    secret.dispose();
    super.dispose();
  }

  Future<void> connect({bool demo = false}) async {
    if (busy) return;
    _interacted = true;
    FocusScope.of(context).unfocus();
    setState(() {
      busy = true;
      hidden = true;
      error = '';
    });
    try {
      Json? initial;
      ServerProfile? profile;
      bool saveFailed = false;
      if (!demo) {
        final target = serverUri(address.text).toString();
        if (_sessions.any((s) => s.address == target)) {
          setState(() => error = '该服务器已连接，请从「我的服务器」切换。');
          return;
        }
        profile = ServerProfile(
          name: _remember ? name.text : '',
          address: target,
          secret: secret.text,
        );
        final api = _connecting = widget.createApi(
          profile.address,
          profile.secret,
          allowInvalidCertificate: _allowInvalidCertificate,
        );
        initial = await api.call({'op': 'serverstatus'}) as Json;
        if (!mounted) return;
        if (_remember) {
          try {
            await widget.profiles.save(profile);
          } catch (_) {
            saveFailed = true;
          }
        }
      }
      if (!mounted) return;
      final session = _ServerSession(
        api: _connecting,
        initial: initial,
        address: profile?.address ?? '',
        name: profile?.name ?? '离线演示',
      );
      _connecting = null;
      _sessions.add(session);
      _select(session);
      if (saveFailed) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('已连接，未保存'),
            content: const Text('本机安全存储不可用，请保管好连接密钥。'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('知道了'),
              ),
            ],
          ),
        );
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      _connecting?.close();
      _connecting = null;
      if (mounted) setState(() => busy = false);
    }
  }

  void _select(_ServerSession session) {
    FocusScope.of(context).unfocus();
    if (_active == null && session.api != null) _clear();
    setState(() {
      _allowInvalidCertificate = false;
      _active = session;
    });
  }

  void _disconnect(_ServerSession session) {
    FocusScope.of(context).unfocus();
    setState(() {
      _sessions.remove(session);
      _active = _sessions.lastOrNull;
    });
    session.api?.close();
  }

  void _showForm(ServerProfile? profile) {
    _clear();
    if (profile != null) {
      _loadedAddress = profile.address;
      address.text = profile.address;
      name.text = profile.name;
      secret.text = profile.secret;
    }
    setState(() {
      _remember = profile != null;
      _active = null;
    });
  }

  void _chooseServer() {
    FocusScope.of(context).unfocus();
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _ServerPicker(
        sessions: _sessions,
        active: _active,
        store: widget.profiles,
        onSelect: _select,
        onForm: _showForm,
        onRemoved: (profile) {
          if (mounted && _loadedAddress == profile.address) _clear();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _sessions.isEmpty,
    onPopInvokedWithResult: (popped, _) {
      if (popped || busy || _sessions.isEmpty) return;
      final navigator = _active?.routes.currentState;
      if (navigator != null && navigator.canPop()) {
        navigator.maybePop();
      } else if (_active == null) {
        _select(_sessions.last);
      } else {
        _disconnect(_active!);
      }
    },
    child: Stack(
      fit: StackFit.expand,
      children: [
        if (_active == null) _loginForm(),
        for (final session in _sessions)
          Visibility(
            key: ObjectKey(session),
            visible: _active == session,
            maintainState: true,
            child: ScaffoldMessenger(
              // Keep each full-screen terminal on its own navigation stack.
              child: Navigator(
                key: session.routes,
                onDidRemovePage: (_) {},
                pages: [
                  MaterialPage<void>(
                    child: Home(
                      api: session.api,
                      initial: session.initial,
                      address: session.endpoint,
                      name: session.name,
                      active: _active == session,
                      onSwitch: session.api == null ? null : _chooseServer,
                      onDisconnect: () => _disconnect(session),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );

  Widget _loginForm() => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const _AppLogo(44),
                    const SizedBox(width: 12),
                    const Expanded(child: Text('星巡运维', style: heading)),
                    TextButton.icon(
                      onPressed: busy ? null : _chooseServer,
                      icon: const Icon(Icons.dns_outlined, size: 19),
                      label: const Text('我的服务器'),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                const Text(
                  '连接服务器',
                  style: TextStyle(
                    fontSize: 30,
                    color: navy,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                const Text('查看主机与容器状态，运行命令或向 AI 提问。'),
                const SizedBox(height: 20),
                TextField(
                  key: const ValueKey('address'),
                  controller: address,
                  onChanged: _onAddressEdit,
                  enabled: !busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'https://ops.example.com',
                    prefixIcon: Icon(Icons.dns_outlined),
                  ),
                ),
                if (_remember) ...[
                  gap,
                  TextField(
                    key: const ValueKey('serverName'),
                    controller: name,
                    enabled: !busy,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '服务器名称（选填）',
                      hintText: '例如，上海生产环境',
                      prefixIcon: Icon(Icons.label_outline),
                    ),
                  ),
                ],
                gap,
                TextField(
                  key: const ValueKey('secret'),
                  controller: secret,
                  onChanged: _onEdit,
                  enabled: !busy,
                  obscureText: hidden,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  decoration: InputDecoration(
                    labelText: '连接密钥',
                    hintText: '64 位十六进制',
                    prefixIcon: const Icon(Icons.key),
                    suffixIcon: IconButton(
                      tooltip: hidden ? '显示密钥' : '隐藏密钥',
                      onPressed: busy
                          ? null
                          : () => setState(() => hidden = !hidden),
                      icon: Icon(
                        hidden
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '未提交的登录草稿可加密暂存 30 分钟。',
                        style: TextStyle(
                          color: Color(0xff526680),
                          fontSize: 13,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: busy ? null : _clear,
                      child: const Text('清空'),
                    ),
                  ],
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _remember,
                  title: const Text('保存到本机'),
                  subtitle: _remember
                      ? const Text('连接成功后在本机安全存储中保存地址和密钥，更新同址记录。')
                      : null,
                  onChanged: busy
                      ? null
                      : (value) => setState(() => _remember = value!),
                ),
                if (defaultTargetPlatform == TargetPlatform.iOS)
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    value: _allowInvalidCertificate,
                    onChanged: busy || _httpsTarget == null
                        ? null
                        : (value) =>
                              setState(() => _allowInvalidCertificate = value),
                    title: const Text('忽略 HTTPS 证书验证'),
                    subtitle: _allowInvalidCertificate
                        ? Text(
                            '仅本次连接。无法确认服务器身份，可能遭到中间人攻击。',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          )
                        : null,
                  ),
                if (storageError.isNotEmpty)
                  Text(storageError, style: const TextStyle(color: Colors.red)),
                if (error.isNotEmpty)
                  Text(error, style: const TextStyle(color: Colors.red)),
                gap,
                FilledButton(
                  onPressed: busy ? null : () => connect(),
                  child: Text(busy ? '正在连接…' : '连接'),
                ),
                if (_sessions.isEmpty)
                  TextButton(
                    onPressed: busy ? null : () => connect(demo: true),
                    child: const Text('体验离线演示'),
                  )
                else
                  TextButton(
                    onPressed: busy ? null : () => _select(_sessions.last),
                    child: const Text('返回已连接服务器'),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class Home extends StatefulWidget {
  const Home({
    super.key,
    required this.api,
    required this.initial,
    required this.address,
    required this.name,
    required this.active,
    required this.onSwitch,
    required this.onDisconnect,
  });
  final ServerApi? api;
  final Json? initial;
  final String address, name;
  final bool active;
  final VoidCallback? onSwitch;
  final VoidCallback onDisconnect;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int index = 0;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      automaticallyImplyLeading: false,
      title: Tooltip(
        message: widget.onSwitch == null ? '离线演示' : '切换服务器',
        child: InkWell(
          onTap: widget.onSwitch,
          borderRadius: BorderRadius.circular(10),
          child: Row(
            children: [
              const _AppLogo(36),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.name.isEmpty ? widget.address : widget.name,
                      overflow: TextOverflow.ellipsis,
                      style: heading,
                    ),
                    if (widget.name.isNotEmpty && widget.api != null)
                      Text(
                        widget.address,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
              if (widget.onSwitch != null) const Icon(Icons.expand_more),
            ],
          ),
        ),
      ),
      actions: [
        if (widget.api?.ignoresCertificate == true)
          Tooltip(
            message: '本次连接已忽略 HTTPS 证书验证',
            child: Icon(
              Icons.warning_amber_rounded,
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        IconButton(
          tooltip: '断开连接',
          onPressed: widget.onDisconnect,
          icon: const Icon(Icons.logout),
        ),
      ],
    ),
    body: SafeArea(
      bottom: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: IndexedStack(
            index: index,
            children: [
              Monitor(
                api: widget.api,
                initial: widget.initial,
                docker: false,
                active: widget.active && index == 0,
              ),
              Console(api: widget.api, chat: true),
              Monitor(
                api: widget.api,
                initial: null,
                docker: true,
                active: widget.active && index == 2,
              ),
              Console(
                api: widget.api,
                chat: false,
                address: widget.address,
                onSwitch: widget.onSwitch,
              ),
              CinemaRemote(
                api: widget.api,
                address: widget.address,
                active: widget.active && index == 4,
              ),
            ],
          ),
        ),
      ),
    ),
    bottomNavigationBar: NavigationBar(
      backgroundColor: Colors.white,
      indicatorColor: const Color(0xffdfeaff),
      selectedIndex: index,
      onDestinationSelected: (i) {
        FocusScope.of(context).unfocus();
        setState(() => index = i);
      },
      destinations: const [
        NavigationDestination(icon: Icon(Icons.dns_outlined), label: '服务器'),
        NavigationDestination(
          icon: Icon(Icons.auto_awesome_outlined),
          label: 'Playground',
        ),
        NavigationDestination(icon: Icon(Icons.layers_outlined), label: '容器'),
        NavigationDestination(icon: Icon(Icons.terminal), label: '命令行'),
        NavigationDestination(icon: Icon(Icons.movie_outlined), label: '影院'),
      ],
    ),
  );
}
