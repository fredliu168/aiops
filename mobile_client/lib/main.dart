import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm/xterm.dart' as xt;

import 'api.dart';
import 'login_draft.dart';
import 'network_traffic.dart';

part 'monitor.dart';
part 'traffic_panel.dart';
part 'container_tile.dart';
part 'console.dart';
part 'terminal_page.dart';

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
  const Login({super.key, this.drafts = const LoginDraftStore()});
  final LoginDraftStore drafts;
  @override
  State<Login> createState() => _LoginState();
}

class _LoginState extends State<Login> with WidgetsBindingObserver {
  final address = TextEditingController(), secret = TextEditingController();
  late final LoginDraftStore _store;
  Future<void> _pending = Future.value();
  LoginDraft? _snapshot;
  bool _interacted = false, _away = false, _connected = false;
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
      if (!_connected) _saveSnapshot();
      if (!hidden) setState(() => hidden = true);
    }
  }

  void _onEdit(String _) {
    _interacted = true;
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
    address.clear();
    secret.clear();
    setState(() {
      hidden = true;
      error = '';
    });
    _queue(_store.clear);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    address.dispose();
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
    ServerApi? api;
    try {
      Json? initial;
      if (!demo) {
        api = ServerApi(
          address.text,
          secret.text,
          allowInvalidCertificate: _allowInvalidCertificate,
        );
        initial = await api.call({'op': 'serverstatus'}) as Json;
      }
      if (!mounted) return;
      _allowInvalidCertificate = false;
      if (!demo) {
        _connected = true;
        _snapshot = null;
        secret.clear();
        _queue(_store.clear);
      }
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => Home(
            api: api,
            initial: initial,
            address: demo ? '离线演示' : serverUri(address.text).authority,
          ),
        ),
      );
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      api?.close();
      _connected = false;
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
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
                    const _AppLogo(54),
                    const SizedBox(width: 12),
                    const Text('星巡运维', style: heading),
                  ],
                ),
                const SizedBox(height: 40),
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
                const SizedBox(height: 28),
                TextField(
                  controller: address,
                  onChanged: _onEdit,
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
                gap,
                TextField(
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
                        '切出后草稿在本机加密暂存，30 分钟内可恢复。',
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
                TextButton(
                  onPressed: busy ? null : () => connect(demo: true),
                  child: const Text('体验离线演示'),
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
  });
  final ServerApi? api;
  final Json? initial;
  final String address;
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int index = 0;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      automaticallyImplyLeading: false,
      title: Row(
        children: [
          const _AppLogo(36),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              widget.address,
              overflow: TextOverflow.ellipsis,
              style: heading,
            ),
          ),
        ],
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
          onPressed: () => Navigator.pop(context),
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
                active: index == 0,
              ),
              Console(api: widget.api, chat: true),
              Monitor(
                api: widget.api,
                initial: null,
                docker: true,
                active: index == 2,
              ),
              Console(api: widget.api, chat: false, address: widget.address),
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
      ],
    ),
  );
}
