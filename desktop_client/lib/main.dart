import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show Factory, defaultTargetPlatform;
import 'package:flutter/gestures.dart'
    show
        HitTestResult,
        PointerDownEvent,
        PointerMoveEvent,
        EagerGestureRecognizer;
import 'package:flutter/rendering.dart' show RenderMetaData, CustomPainter;

import 'package:crypto/crypto.dart' hide Hmac;
import 'package:cryptography/cryptography.dart';
import 'package:file_picker/file_picker.dart';
// ignore: deprecated_member_use
import 'package:material_ui/material_ui.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:path_provider/path_provider.dart'
    show
        getApplicationCacheDirectory,
        getApplicationDocumentsDirectory,
        getApplicationSupportDirectory,
        getDownloadsDirectory;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:re_editor/re_editor.dart';
import 'package:re_highlight/languages/all.dart' show builtinAllLanguages;
import 'package:re_highlight/re_highlight.dart' show Mode;
import 'package:re_highlight/styles/all.dart' show builtinAllThemes;
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart'
    show MarkdownBody, MarkdownElementBuilder;
import 'package:markdown/markdown.dart' as md;
import 'package:pasteboard/pasteboard.dart';
import 'package:pdfrx/pdfrx.dart' as pdf;
import 'package:archive/archive_io.dart' show TarFileEncoder;
import 'package:flutter/services.dart'
    show
        MethodChannel,
        StandardMessageCodec,
        MouseCursor,
        MouseCursorSession,
        Clipboard,
        ClipboardData,
        LogicalKeyboardKey,
        KeyEvent,
        KeyDownEvent,
        KeyUpEvent,
        HardwareKeyboard;
import 'package:xterm/xterm.dart' as xt;

import 'archive_tool.dart';
import 'excel_file.dart';
import 'load_monitor.dart';
import 'network_monitor.dart';

part 'file_editor.dart';
part 'pdf_reader.dart';
part 'files_panel.dart';
part 'docker_panel.dart';
part 'ports_panel.dart';
part 'settings.dart';
part 'desktop_layout.dart';
part 'desktop_windows.dart';
part 'nginx_panel.dart';
part 'shell_panel.dart';
part 'admin_approval.dart';
part 'playground_panel.dart';
part 'network_panel.dart';
part 'archive_panel.dart';
part 'excel_panel.dart';
part 'mac_menu.dart';
part 'mac_dialog.dart';
part 'clipboard_text_field.dart';
part 'browser_panel.dart';
part 'local_files.dart';
part 'load_panel.dart';

const ink = Color(0xFF172039);
const muted = Color(0xFF68748C);
const brandBlue = Color(0xFF315CF4);
const paleBlue = Color(0xFFEAF0FF);
const green = Color(0xFF24A443);

void main() => runApp(const XingxunDesktopApp());

class XingxunDesktopApp extends StatefulWidget {
  const XingxunDesktopApp({super.key, this.createApi = ServerApi.new});
  final ServerApi Function(ServerProfile, String) createApi;
  @override
  State<XingxunDesktopApp> createState() => _AppState();
}

/// 用于在没有 Scaffold 上下文时（例如顶部菜单）弹提示。
final scaffoldMessengerKey = GlobalKey<ScaffoldMessengerState>();

class _AppState extends State<XingxunDesktopApp> {
  String language = 'zh';
  bool dark = false, desktop = false;

  /// 自定义壁纸的本地路径（拷进应用支持目录，避免沙盒授权失效）。
  String? wallpaper;
  @override
  void initState() {
    super.initState();
    loadAppearance();
  }

  Future<void> loadAppearance() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() {
        language = prefs.getString('ui.language') == 'en' ? 'en' : 'zh';
        dark = prefs.getBool('ui.dark') ?? false;
        desktop = prefs.getBool('ui.desktop') ?? false;
        wallpaper = prefs.getString('ui.wallpaper');
      });
    }
  }

  /// 选一张本地图片做壁纸：拷贝到应用支持目录后保存路径。
  ///
  /// 沙盒应用重启后原路径的授权可能失效，所以统一拷进应用容器。
  Future<void> chooseWallpaper() async {
    final picked = await FilePicker.pickFile(dialogTitle: '选择壁纸图片');
    final source = picked?.path;
    if (source == null || !mounted) return;
    try {
      final dir = await getApplicationSupportDirectory();
      final saved = await importWallpaper(File(source), dir);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('ui.wallpaper', saved);
      if (!mounted) return;
      setState(() => wallpaper = saved);
    } catch (error) {
      if (!mounted) return;
      final messenger = scaffoldMessengerKey.currentState;
      messenger?.showSnackBar(SnackBar(content: Text('更换壁纸失败：$error')));
    }
  }

  Future<void> resetWallpaper() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('ui.wallpaper');
    if (!mounted) return;
    setState(() => wallpaper = null);
  }

  Future<void> changeAppearance({
    String? locale,
    bool? night,
    bool? desktopStyle,
  }) async {
    setState(() {
      language = locale ?? language;
      dark = night ?? dark;
      desktop = desktopStyle ?? desktop;
    });
    final prefs = await SharedPreferences.getInstance();
    if (locale != null) await prefs.setString('ui.language', locale);
    if (night != null) await prefs.setBool('ui.dark', night);
    if (desktopStyle != null) await prefs.setBool('ui.desktop', desktopStyle);
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    scaffoldMessengerKey: scaffoldMessengerKey,
    title: '星巡 AI 智能运维',
    debugShowCheckedModeBanner: false,
    locale: Locale(language),
    supportedLocales: const [Locale('zh'), Locale('en')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    darkTheme: ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(
        seedColor: brandBlue,
        brightness: Brightness.dark,
      ),
      scaffoldBackgroundColor: const Color(0xff141821),
      fontFamily: 'sans-serif',
    ),

    theme: ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: const Color(0xFFF6F8FC),
      colorScheme: ColorScheme.fromSeed(seedColor: brandBlue),
      fontFamily: 'sans-serif',
      appBarTheme: const AppBarTheme(
        backgroundColor: Colors.white,
        foregroundColor: ink,
      ),
      // 普通 PopupMenuButton 也走 macOS 观感（自定义菜单见 mac_menu.dart）。
      popupMenuTheme: macPopupMenuTheme(
        ThemeData(
          brightness: Brightness.light,
          colorScheme: ColorScheme.fromSeed(seedColor: brandBlue),
        ),
      ),
      cardTheme: CardThemeData(
        color: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: Color(0xFFDCE2EC)),
        ),
      ),
    ),
    home: DesktopHome(createApi: widget.createApi),
  );
}

class ServerProfile {
  const ServerProfile({
    required this.id,
    required this.name,
    required this.origin,
    this.caCertPath = '',
    this.caData = '',
    this.allowInvalidCertificate = false,
    this.rememberSecret = false,
  });

  final String id;
  final String name;
  final String origin;
  final String caCertPath;
  final String caData;
  final bool allowInvalidCertificate;
  final bool rememberSecret;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'origin': origin,
    'caCertPath': caCertPath,
    'caData': caData,
    'allowInvalidCertificate': allowInvalidCertificate,
    'rememberSecret': rememberSecret,
  };

  factory ServerProfile.fromJson(Map<String, dynamic> value) => ServerProfile(
    id: value['id'] as String,
    name: value['name'] as String? ?? '',
    origin: value['origin'] as String,
    caData: value['caData'] as String? ?? '',
    caCertPath: value['caCertPath'] as String? ?? '',
    allowInvalidCertificate: value['allowInvalidCertificate'] as bool? ?? false,
    rememberSecret: value['rememberSecret'] as bool? ?? false,
  );
}

class ServerApi {
  ServerApi(ServerProfile profile, String secret)
    : this._(profile, _decodeHex(secret));
  ServerApi._(this.profile, this._secret) {
    SecurityContext? context;
    if (!profile.allowInvalidCertificate && profile.caCertPath.isNotEmpty) {
      context = SecurityContext(withTrustedRoots: true);
      if (profile.caData.isNotEmpty) {
        context.setTrustedCertificatesBytes(base64Decode(profile.caData));
      } else {
        try {
          context.setTrustedCertificates(profile.caCertPath);
        } on FileSystemException {
          throw StateError('请在高级 TLS 设置中重新选择一次 CA 证书并保存。');
        }
      }
    }
    _http = HttpClient(context: context)
      ..connectionTimeout = const Duration(seconds: 12)
      ..badCertificateCallback = profile.allowInvalidCertificate
          ? (_, host, port) => host == _origin.host && port == _origin.port
          : null;
  }

  final ServerProfile profile;
  final List<int> _secret;
  late final HttpClient _http;
  String? adminSession;
  String? adminUsername;
  String? adminReadToken;
  Future<dynamic> Function(Map<String, Object?>)? privilegedSave;

  Future<void> loginAdministrator(String username, String password) async {
    final result = await call({
      'op': 'admin',
      'request': {
        'action': 'login',
        'username': username,
        'password': password,
      },
    });
    if (result['role'] != 'admin') {
      await call({
        'op': 'admin',
        'request': {'action': 'logout', 'session': result['session']},
      });
      throw StateError('需要管理员账号');
    }
    adminSession = result['session'] as String;
    adminUsername = result['username'] as String;
    try {
      final operation = <String, Object?>{'action': 'host_read_session'};
      final approval = await approveAdministratorOperation(operation, password);
      final executed = await executeAdministratorOperation(
        operation,
        approval['approval'] as String,
      );
      adminReadToken = executed['result']['token'] as String;
    } catch (_) {
      await logoutAdministrator();
      rethrow;
    }
  }

  Future<void> logoutAdministrator() async {
    final session = adminSession;
    final readToken = adminReadToken;
    adminReadToken = null;
    if (readToken != null) {
      try {
        await call({
          'op': 'hostread',
          'operation': {'action': 'session_close', 'token': readToken},
        });
      } catch (_) {
        /* The local capability is discarded even if the server is unreachable. */
      }
    }
    adminSession = null;
    adminUsername = null;
    if (session != null) {
      await call({
        'op': 'admin',
        'request': {'action': 'logout', 'session': session},
      });
    }
  }

  Future<Map<String, dynamic>> approveAdministratorOperation(
    Map<String, Object?> operation,
    String password,
  ) async {
    final session = adminSession;
    if (session == null) throw StateError('请先登录服务器管理员账号');
    final result = await call({
      'op': 'admin',
      'request': {
        'action': 'approve',
        'session': session,
        'password': password,
        'operation': operation,
      },
    });
    return Map<String, dynamic>.from(result as Map);
  }

  Future<dynamic> executeAdministratorOperation(
    Map<String, Object?> operation,
    String approval,
  ) async {
    final session = adminSession;
    if (session == null) throw StateError('请先登录服务器管理员账号');
    return call({
      'op': 'admin',
      'request': {
        'action': 'consume',
        'session': session,
        'approval': approval,
        'operation': operation,
      },
    });
  }

  Uri get _origin => Uri.parse(profile.origin);

  static List<int> _decodeHex(String value) {
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value)) {
      throw const FormatException('连接密钥必须是 64 位十六进制字符');
    }
    return [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ];
  }

  Future<Map<String, dynamic>> _request(
    String path, {
    Map<String, Object?>? body,
  }) async {
    final request = await _http.postUrl(_origin.resolve(path));
    request.headers.contentType = ContentType.json;
    if (body != null) request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    final bytes = await response.fold<BytesBuilder>(
      BytesBuilder(),
      (buffer, part) => buffer..add(part),
    );
    final text = utf8.decode(bytes.takeBytes(), allowMalformed: true);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        'HTTP ${response.statusCode}${text.isEmpty ? '' : '：$text'}',
      );
    }
    if (text.isEmpty) return <String, dynamic>{};
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<bool> checkHealth() async {
    final request = await _http.getUrl(_origin.resolve('/health'));
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode == 200;
  }

  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
    if (adminReadToken != null && prefix.isEmpty) {
      final op = operation['op'];
      if (op == 'hostread' &&
          [
            'nginx_inventory',
            'nginx_read_path',
            'nginx_targets',
          ].contains((operation['operation'] as Map?)?['action'])) {
        return call({
          'op': 'hostread',
          'operation': {
            'action': 'session_read',
            'session': adminSession,
            'token': adminReadToken,
            'operation': operation['operation'],
          },
        });
      }
      final path =
          '/${(operation['path'] as String? ?? '.').replaceAll(RegExp(r'^/+'), '')}';
      if (op == 'home' || op == 'page' || op == 'read' || op == 'range') {
        return call({
          'op': 'hostread',
          'operation': {
            'action': 'session_read',
            'session': adminSession,
            'token': adminReadToken,
            'operation': {
              'action': op == 'range'
                  ? 'file_range'
                  : op == 'read'
                  ? 'file_bytes'
                  : 'file_page',
              'offset': operation['offset'] ?? 0,
              'probe': operation['probe'] ?? false,
              'version': operation['version'],
              'path': path,
              'after': operation['after'],
              'hide_hidden': operation['hide_hidden'] ?? false,
            },
          },
        });
      }
      if (op == 'edit' || op == 'upload') {
        String text;
        if (op == 'upload') {
          final save = <String, Object?>{
            'action': 'file_save',
            'path': path,
            'data': operation['data'],
            'version': sha256.convert(<int>[]).toString(),
          };
          if (privilegedSave == null) throw StateError('请重新登录管理员');
          await privilegedSave!(save);
          return true;
        } else {
          text = operation['text'] as String;
          if (operation['append'] == true) {
            final original = await call({
              'op': 'read',
              'path': operation['path'],
            });
            text = utf8.decode(base64Decode(original['data'] as String)) + text;
          }
        }
        final save = <String, Object?>{
          'action': 'file_save',
          'path': path,
          'text': text,
          'version':
              operation['original'] ?? sha256.convert(<int>[]).toString(),
        };
        if (privilegedSave == null) throw StateError('请重新登录管理员');
        await privilegedSave!(save);
        return true;
      }
      if ([
        'mkdir',
        'delete',
        'rename',
        'move',
        'part',
        'range',
        'save',
      ].contains(op)) {
        throw StateError('管理员模式请使用宿主机文件编辑入口执行此操作');
      }
    }
    var stage = 'TLS 握手 / 请求挑战';
    try {
      final offer = await _request('$prefix/v1/challenge');
      final challenge = offer['challenge'] as String?;
      if (challenge == null || challenge.isEmpty) {
        throw const FormatException('服务端没有返回认证挑战');
      }
      final requestKey = await _derive(challenge, 'request');
      final responseKey = await _derive(challenge, 'response');
      final iv = List<int>.generate(12, (_) => Random.secure().nextInt(256));
      final requestBox = await AesGcm.with256bits().encrypt(
        utf8.encode(jsonEncode(operation)),
        secretKey: requestKey,
        nonce: iv,
      );
      final requestData = [...requestBox.cipherText, ...requestBox.mac.bytes];
      stage = '提交加密请求';
      final reply = await _request(
        '$prefix/v1/call',
        body: {
          'challenge': challenge,
          'iv': base64Encode(iv),
          'data': base64Encode(requestData),
        },
      );
      if (reply['challenge'] != challenge) {
        throw const FormatException('服务端响应挑战不匹配');
      }
      final sealed = base64Decode(reply['data'] as String);
      if (sealed.length < 16) throw const FormatException('服务端密文格式无效');
      final responseBox = SecretBox(
        sealed.sublist(0, sealed.length - 16),
        nonce: base64Decode(reply['iv'] as String),
        mac: Mac(sealed.sublist(sealed.length - 16)),
      );
      final plain = await AesGcm.with256bits().decrypt(
        responseBox,
        secretKey: responseKey,
      );
      final result = jsonDecode(utf8.decode(plain));
      if (result is Map<String, dynamic> && result.containsKey('error')) {
        throw StateError(result['error'].toString());
      }
      if (result is Map<String, dynamic> && result.containsKey('ok')) {
        return result['ok'];
      }
      throw const FormatException('服务端响应缺少业务结果');
    } on HandshakeException catch (error) {
      final detail = error.toString();
      final reason = detail.contains('CERTIFICATE_VERIFY_FAILED')
          ? 'HTTPS 证书校验失败'
          : 'TLS 握手失败';
      throw StateError(
        '连接阶段：$stage\n目标：${_origin.host}:${_origin.port}\n$reason：$detail',
      );
    } on SocketException catch (error) {
      final osError = error.osError;
      throw StateError(
        '连接阶段：$stage\n目标：${error.address?.address ?? _origin.host}:${error.port ?? _origin.port}\n'
        'SocketException：${osError?.message ?? error.message}'
        '${osError == null ? '' : '（errno ${osError.errorCode}）'}',
      );
    }
  }

  Future<SecretKey> _derive(String challenge, String direction) =>
      Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(_secret),
        nonce: utf8.encode(challenge),
        info: utf8.encode('api-ssh/v1/$direction'),
      );

  void close() => _http.close(force: true);
}

/// 当前处在最前面的桌面窗口（section 名）；原生网页视图据此决定是否显示。
final frontDesktopSection = ValueNotifier<String?>(null);

/// 把目录选择器返回的 [Uri] 转成本地路径。
///
/// 不同平台/版本的 file_picker 有时返回 `file:///…`，有时直接返回普通路径
/// （没有 scheme），后者用 `toFilePath()` 会抛异常，这里都兜住。
String localPathFrom(Uri uri, {bool? windows}) {
  final useWindows = windows ?? Platform.isWindows;
  if (uri.hasScheme && uri.scheme == 'file') {
    return uri.toFilePath(windows: useWindows);
  }
  if (!uri.hasScheme) return uri.path;
  // Some pickers return C:/Users/... as a URI whose scheme is the drive letter.
  if (useWindows && RegExp(r'^[a-zA-Z]$').hasMatch(uri.scheme)) {
    return '${uri.scheme.toUpperCase()}:${uri.path.replaceAll('/', r'\')}';
  }
  return uri.toString();
}

/// 把选中的图片复制到 [dir]，返回持久路径。
///
/// 沙盒应用在重启后不一定还有原文件所在目录的授权，所以壁纸要拷进
/// 应用自己的容器目录里。
Future<String> importWallpaper(File source, Directory dir) async {
  if (!await dir.exists()) await dir.create(recursive: true);
  final extension = source.path.split('.').last.toLowerCase();
  final safe =
      const {
        'png',
        'jpg',
        'jpeg',
        'webp',
        'avif',
        'heic',
        'gif',
      }.contains(extension)
      ? extension
      : 'png';
  final target = File('${dir.path}/wallpaper.$safe');
  await source.copy(target.path);
  return target.path;
}

class DesktopHome extends StatefulWidget {
  const DesktopHome({super.key, this.createApi = ServerApi.new});
  final ServerApi Function(ServerProfile, String) createApi;

  @override
  State<DesktopHome> createState() => _DesktopHomeState();
}

class _DesktopHomeState extends State<DesktopHome> {
  static const _profilesKey = 'xingxun.desktop.servers.v1';
  static const _secureStorage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  final _ephemeralKeys = <String, String>{};
  final _online = <String, bool?>{};
  List<ServerProfile> _servers = [];
  ServerProfile? _activeServer;
  int _fileIdentityGeneration = 0;
  ServerApi? _api;
  Map<String, dynamic>? _status;
  String _section = 'servers';
  bool _sidebarCollapsed = false;
  List<String> _dockOrder = [..._DesktopLayout._apps.map((app) => app.section)];
  final _desktopWindows = GlobalKey<_DesktopWindowsState>();
  ServerApi? _playgroundServer;
  var _shellKey = GlobalKey<_ShellPanelState>();
  bool _loading = true;
  String? _connectingId;

  @override
  void initState() {
    super.initState();
    _loadServers();
  }

  @override
  void dispose() {
    _closeFloatingEditors();
    _api?.close();
    super.dispose();
  }

  Future<void> _loadServers() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final savedOrder = preferences.getStringList('ui.dockOrder') ?? [];
      final defaults = [..._dockOrder];
      _dockOrder = {
        ...savedOrder.where(defaults.contains),
        ...defaults,
      }.toList();
      final encoded = preferences.getString(_profilesKey);
      if (encoded != null) {
        final rows = jsonDecode(encoded) as List<dynamic>;
        _servers = rows
            .map((row) => ServerProfile.fromJson(row as Map<String, dynamic>))
            .toList();
      }
    } catch (error) {
      _message('读取本机服务器清单失败：$error');
    }
    if (mounted) setState(() => _loading = false);
    for (final server in _servers) {
      _probe(server);
    }
  }

  Future<void> _saveServers() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      _profilesKey,
      jsonEncode(_servers.map((item) => item.toJson()).toList()),
    );
  }

  Future<String?> _secretFor(ServerProfile server) async =>
      _ephemeralKeys[server.id] ??
      (server.rememberSecret
          ? await _secureStorage.read(key: 'server-key-${server.id}')
          : null);

  Future<void> _probe(ServerProfile server) async {
    if (!mounted) return;
    setState(() => _online[server.id] = null);
    try {
      final secret = await _secretFor(server);
      final api = widget.createApi(
        server,
        secret ?? List.filled(64, '0').join(),
      );
      final online = await api.checkHealth();
      api.close();
      if (mounted) setState(() => _online[server.id] = online);
    } catch (_) {
      if (mounted) setState(() => _online[server.id] = false);
    }
  }

  Future<void> _editServer([ServerProfile? existing]) async {
    final name = TextEditingController(text: existing?.name ?? '');
    final address = TextEditingController();
    final port = TextEditingController(text: '8010');
    final secret = TextEditingController(
      text: existing == null ? '' : await _secretFor(existing) ?? '',
    );
    if (!mounted) {
      for (final controller in [name, address, port, secret]) {
        controller.dispose();
      }
      return;
    }
    var protocol = 'https';
    var remember = existing?.rememberSecret ?? false;
    var caData = existing?.caData ?? '';
    var caPath = existing?.caCertPath ?? '';
    var allowInvalidCertificate = existing?.allowInvalidCertificate ?? false;
    if (existing != null) {
      final uri = Uri.parse(existing.origin);
      address.text = uri.host;
      port.text =
          '${uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80)}';
      protocol = uri.scheme;
    }

    final result = await showMacDialog<ServerProfile>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _DialogTextControllers(
        controllers: [name, address, port, secret],
        child: StatefulBuilder(
          builder: (context, setModalState) {
            return MacDialog(
              title: _UiLabel(existing == null ? '添加服务器' : '编辑服务器'),
              content: SizedBox(
                width: 480,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ClipboardTextField(
                        controller: name,
                        decoration: InputDecoration(
                          labelText: _ui(context, '服务器名称'),
                          hintText: _ui(context, '例如：华东生产集群'),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: ClipboardTextField(
                              controller: address,
                              decoration: InputDecoration(
                                labelText: _ui(context, 'IP / 域名'),
                                hintText: '192.168.1.20',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          SizedBox(
                            width: 128,
                            child: ClipboardTextField(
                              controller: port,
                              keyboardType: TextInputType.number,
                              decoration: InputDecoration(
                                labelText: _ui(context, '服务端口'),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        initialValue: protocol,
                        decoration: InputDecoration(
                          labelText: _ui(context, '连接协议'),
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'https',
                            child: _UiLabel('HTTPS · 远程管理'),
                          ),
                          DropdownMenuItem(
                            value: 'http',
                            child: _UiLabel('HTTP · 本机 SSH 隧道'),
                          ),
                        ],
                        onChanged: (value) =>
                            setModalState(() => protocol = value ?? 'https'),
                      ),
                      const SizedBox(height: 12),
                      ClipboardTextField(
                        controller: secret,
                        obscureText: true,
                        decoration: InputDecoration(
                          labelText: _ui(context, '连接密钥'),
                          hintText: _ui(context, '64 位十六进制密钥'),
                        ),
                      ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        value: remember,
                        title: const _UiLabel('在本机安全存储中保存密钥'),
                        onChanged: (value) =>
                            setModalState(() => remember = value ?? false),
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        title: const _UiLabel('高级 TLS 设置（可选）'),
                        subtitle: Text(
                          caPath.isEmpty
                              ? '私有 CA 服务器可添加 PEM 根证书'
                              : '已配置：${caPath.split(Platform.pathSeparator).last}',
                        ),
                        children: [
                          Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                final file = await FilePicker.pickFile(
                                  type: FileType.custom,
                                  allowedExtensions: const [
                                    'pem',
                                    'crt',
                                    'cer',
                                  ],
                                );
                                if (file != null && file.path != null) {
                                  try {
                                    final bytes = await file.readAsBytes();
                                    SecurityContext()
                                        .setTrustedCertificatesBytes(bytes);
                                    if (!context.mounted) return;
                                    setModalState(() {
                                      caPath = file.name;
                                      caData = base64Encode(bytes);
                                    });
                                  } catch (error) {
                                    _message('证书导入失败：$error');
                                  }
                                }
                              },
                              icon: const Icon(Icons.upload_file),
                              label: Text(
                                caPath.isEmpty ? '选择 CA 根证书' : '更换 CA 根证书',
                              ),
                            ),
                          ),
                          const Align(
                            alignment: Alignment.centerLeft,
                            child: _UiLabel('证书仅用于本机验证服务器身份，客户端仍会严格校验 TLS。'),
                          ),
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            value: allowInvalidCertificate,
                            title: const _UiLabel('忽略 HTTPS 证书验证'),
                            subtitle: const _UiLabel(
                              '仅用于可信网络中的临时排障；连接可能遭到中间人攻击。',
                            ),
                            onChanged: protocol == 'https'
                                ? (value) => setModalState(
                                    () => allowInvalidCertificate =
                                        value ?? false,
                                  )
                                : null,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const _UiLabel('取消'),
                ),
                FilledButton(
                  onPressed: () async {
                    final host = address.text.trim();
                    final portNumber = int.tryParse(port.text.trim());
                    final key = secret.text.trim();
                    if (host.isEmpty ||
                        host.contains(RegExp(r'[/#?@\s]')) ||
                        portNumber == null ||
                        portNumber < 1 ||
                        portNumber > 65535) {
                      _message('请检查服务器地址和端口（1–65535）');
                      return;
                    }
                    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(key)) {
                      _message('连接密钥必须是 64 位十六进制字符');
                      return;
                    }
                    final localHost =
                        host == 'localhost' ||
                        host == '::1' ||
                        host.startsWith('127.');
                    if (protocol == 'http' && !localHost) {
                      _message('HTTP 仅允许用于本机 SSH 隧道，远程服务器请使用 HTTPS');
                      return;
                    }
                    final normalizedHost =
                        host.startsWith('[') && host.endsWith(']')
                        ? host.substring(1, host.length - 1)
                        : host;
                    final origin = Uri(
                      scheme: protocol,
                      host: normalizedHost,
                      port: portNumber,
                    ).origin;
                    final id =
                        existing?.id ??
                        DateTime.now().microsecondsSinceEpoch.toString();
                    final duplicate = _servers.any(
                      (item) => item.origin == origin && item.id != id,
                    );
                    if (duplicate) {
                      _message('这台服务器已经添加');
                      return;
                    }
                    try {
                      if (remember) {
                        await _secureStorage.write(
                          key: 'server-key-$id',
                          value: key,
                        );
                      } else if (existing?.rememberSecret == true) {
                        await _secureStorage.delete(key: 'server-key-$id');
                      }
                    } catch (error) {
                      _message('钥匙串操作失败：$error');
                      return;
                    }
                    if (!dialogContext.mounted) return;
                    _ephemeralKeys[id] = key;
                    Navigator.pop(
                      dialogContext,
                      ServerProfile(
                        id: id,
                        name: name.text.trim(),
                        origin: origin,
                        caCertPath: caPath,
                        caData: caData,
                        allowInvalidCertificate: allowInvalidCertificate,
                        rememberSecret: remember,
                      ),
                    );
                  },
                  child: const _UiLabel('保存服务器'),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (result != null && mounted) {
      final active = _activeServer;
      final reconnect =
          active?.id == result.id &&
          (active!.origin != result.origin ||
              active.allowInvalidCertificate !=
                  result.allowInvalidCertificate ||
              active.caCertPath != result.caCertPath ||
              active.caData != result.caData);
      if (reconnect) {
        _closeFloatingEditors();
        _api?.close();
      }
      setState(() {
        _servers.removeWhere((server) => server.id == result.id);
        _servers.add(result);
        if (reconnect) {
          _activeServer = null;
          _api = null;
          _status = null;
          _section = 'servers';
        }
      });
      await _saveServers();
      _probe(result);
      if (reconnect && mounted) await _connect(result);
    }
  }

  Future<void> _removeServer(ServerProfile server) async {
    final ok = await showMacDialog<bool>(
      context: context,
      builder: (context) => MacDialog(
        title: const _UiLabel('删除服务器配置？'),
        content: Text(
          '将从本机客户端移除“${server.name.isEmpty ? server.origin : server.name}”。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const _UiLabel('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const _UiLabel('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _secureStorage.delete(key: 'server-key-${server.id}');
    _ephemeralKeys.remove(server.id);
    _closeFloatingEditors();
    _api?.close();
    setState(() {
      _servers.removeWhere((item) => item.id == server.id);
      _online.remove(server.id);
      if (_activeServer?.id == server.id) {
        _activeServer = null;
        _api = null;
        _status = null;
        _section = 'servers';
      }
    });
    await _saveServers();
  }

  Future<void> _administratorLogin() async {
    final api = _api;
    if (api == null) return;
    if (api.adminSession != null) {
      try {
        await api.logoutAdministrator();
      } catch (error) {
        _message('$error');
      }
      if (mounted) setState(() {});
      return;
    }
    final username = TextEditingController();
    final password = TextEditingController();
    var busy = false;
    String? error;
    await showMacDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => MacDialog(
          title: const Text('服务器管理员登录'),
          content: SizedBox(
            width: 380,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(api.profile.origin),
                TextField(
                  controller: username,
                  enabled: !busy,
                  decoration: const InputDecoration(labelText: '星巡管理员账号'),
                ),
                TextField(
                  controller: password,
                  enabled: !busy,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(labelText: '密码'),
                ),
                if (error != null) Text(error!),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(dialogContext),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy
                  ? null
                  : () async {
                      update(() {
                        busy = true;
                        error = null;
                      });
                      try {
                        await api.loginAdministrator(
                          username.text.trim(),
                          password.text,
                        );
                        api.privilegedSave = (operation) async {
                          if (!mounted) throw StateError('窗口已关闭');
                          final approval = await confirmAdministratorOperation(
                            this.context,
                            api,
                            operation,
                          );
                          if (approval == null) throw StateError('操作已取消');
                          return api.executeAdministratorOperation(
                            operation,
                            approval['approval'] as String,
                          );
                        };
                        password.clear();
                        if (dialogContext.mounted) Navigator.pop(dialogContext);
                      } catch (failure) {
                        password.clear();
                        if (context.mounted)
                          update(() {
                            busy = false;
                            error = failure.toString().replaceFirst(
                              'Bad state: ',
                              '',
                            );
                          });
                      }
                    },
              child: Text(busy ? '认证中…' : '登录'),
            ),
          ],
        ),
      ),
    );
    // Dialog routes finish their closing animation after the future completes.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    username.dispose();
    password.dispose();
    if (mounted) {
      setState(() {
        if (api.adminUsername != null) _fileIdentityGeneration++;
      });
      if (api.adminUsername != null) {
        if (context.findAncestorStateOfType<_AppState>()?.desktop == true) {
          _openSection('files');
        } else {
          setState(() => _section = 'files');
        }
      }
    }
  }

  Future<void> _managedHostFile([String initialPath = '/']) async {
    final api = _api;
    if (api == null) return;
    final path = TextEditingController(text: initialPath);
    final target = await showMacDialog<String>(
      context: context,
      builder: (context) => MacDialog(
        title: const Text('打开宿主机受管文件'),
        content: TextField(
          controller: path,
          decoration: const InputDecoration(labelText: '宿主机绝对路径'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, path.text.trim()),
            child: const Text('打开'),
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 400));
    path.dispose();
    if (target == null || target.isEmpty || !mounted) return;
    try {
      final directory = target.endsWith('/');
      final operation = <String, Object?>{
        'action': directory ? 'file_list' : 'file_read',
        'path': target,
      };
      final approved = await confirmAdministratorOperation(
        context,
        api,
        operation,
      );
      if (approved == null || !mounted) return;
      final reply = await api.executeAdministratorOperation(
        operation,
        approved['approval'] as String,
      );
      final content = reply['result'] as Map;
      if (directory) {
        if (!mounted) return;
        final next = await showMacDialog<String>(
          context: context,
          builder: (context) => MacDialog(
            title: Text('宿主机 $target'),
            content: SizedBox(
              width: 600,
              height: 480,
              child: ListView(
                children: [
                  if (content['truncated'] == true)
                    const Text('已显示前 1000 项，请输入更具体的目录'),
                  for (final entry in content['entries'] as List)
                    ListTile(
                      leading: Icon(
                        entry['directory'] == true
                            ? Icons.folder
                            : Icons.description,
                      ),
                      title: Text(entry['name'] as String),
                      onTap: () => Navigator.pop(
                        context,
                        '${entry["path"]}${entry["directory"] == true ? "/" : ""}',
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
        if (next != null && mounted) await _managedHostFile(next);
        return;
      }
      var version = content['version'] as String;
      if (!mounted) return;
      _openFloatingEditor(
        context,
        (_, _) => FileCodeEditorWindow(
          name: target.split('/').last,
          path: target,
          initialText: content['text'] as String,
          onSave: (text, _) async {
            final save = <String, Object?>{
              'action': 'file_save',
              'path': target,
              'text': text,
              'version': version,
            };
            final approval = await confirmAdministratorOperation(
              context,
              api,
              save,
            );
            if (approval == null) throw StateError('操作已取消');
            await api.executeAdministratorOperation(
              save,
              approval['approval'] as String,
            );
            version = sha256.convert(utf8.encode(text)).toString();
          },
        ),
        title: target,
      );
    } catch (error) {
      if (mounted) _message('$error');
    }
  }

  Future<void> _administratorAudit() async {
    final api = _api;
    if (api == null || api.adminSession == null) return;
    try {
      final records = await api.call({
        'op': 'admin',
        'request': {'action': 'executions', 'session': api.adminSession},
      });
      if (!mounted) return;
      await showMacDialog<void>(
        context: context,
        builder: (context) => MacDialog(
          title: const Text('管理员操作记录'),
          content: SizedBox(
            width: 640,
            height: 420,
            child: SingleChildScrollView(
              child: SelectableText(
                const JsonEncoder.withIndent('  ').convert(records),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) _message('$error');
    }
  }

  Future<void> _connect(ServerProfile server) async {
    if (_connectingId != null) return;
    setState(() => _connectingId = server.id);
    ServerApi? api;
    try {
      final key = await _secretFor(server);
      if (key == null) {
        if (mounted) await _editServer(server);
        return;
      }
      api = widget.createApi(server, key);
      final result =
          await api
                  .call({'op': 'serverstatus'})
                  .timeout(const Duration(seconds: 30))
              as Map<String, dynamic>;
      _closeFloatingEditors();
      _api?.close();
      if (!mounted) return;
      setState(() {
        _api = api;
        _shellKey = GlobalKey<_ShellPanelState>();
        _activeServer = server;
        _status = result;
        _section = 'files';
      });
    } catch (error) {
      api?.close();
      final detail = error.toString().replaceFirst('Bad state: ', '');
      if (!mounted) return;
      await showMacDialog<void>(
        context: context,
        builder: (context) => MacDialog(
          title: const _UiLabel('服务器连接失败'),
          content: SizedBox(
            width: 600,
            // 每次错误都是新对话框，内容不变，可以安全使用 SelectableText。
            child: SingleChildScrollView(child: SelectableText(detail)),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const _UiLabel('关闭'),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) setState(() => _connectingId = null);
    }
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
  }

  Future<void> _refreshStatus() async {
    final api = _api;
    if (api == null) return;
    try {
      final data =
          await api.call({'op': 'serverstatus'}) as Map<String, dynamic>;
      if (mounted && identical(_api, api)) setState(() => _status = data);
    } catch (error) {
      if (identical(_api, api)) {
        _message(error.toString().replaceFirst('Bad state: ', ''));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final desktop =
        context.findAncestorStateOfType<_AppState>()?.desktop ?? false;
    final content = Column(
      children: [
        _topBar(),
        Expanded(
          child: Row(
            children: [
              if (!desktop) _sidebar(),
              Expanded(
                child: _section == 'servers' || _activeServer == null
                    ? _serverPage()
                    : _workspace(),
              ),
            ],
          ),
        ),
      ],
    );
    if (!desktop) return Scaffold(body: _editorBackground(content));
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: _DesktopWallpaper(
              path: (context.findAncestorStateOfType<_AppState>()?.wallpaper),
            ),
          ),
          if (_activeServer == null)
            Positioned.fill(
              child: ColoredBox(color: Colors.black.withValues(alpha: .35)),
            ),
          Column(
            children: [
              _desktopMenuBar(),
              Expanded(
                child: _DesktopWindows(
                  key: _desktopWindows,
                  section: _section,
                  api: _api,
                  builder: _desktopPanel,
                ),
              ),
              ValueListenableBuilder<int>(
                valueListenable: _editorDock,
                builder: (_, _, _) => _desktopDock(),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _desktopPanel(String section) {
    final api = _api;
    if (section == 'servers' || api == null) return _serverPage();
    return Padding(
      padding: section == 'shell' ? EdgeInsets.zero : const EdgeInsets.all(8),
      child: switch (section) {
        'files' => _FilesPanel(
          key: ValueKey('${api.adminUsername}:$_fileIdentityGeneration'),
          api: api,
          notify: _message,
        ),
        'docker' => DockerPanel(api: api, notify: _message),
        'nginx' => _NginxPanel(
          key: ValueKey('${api.adminUsername}:$_fileIdentityGeneration'),
          api: api,
        ),
        'playground' => PlaygroundPanel(api: api, notify: _message),
        'shell' => _ShellPanel(
          api: api,
          notify: _message,
          autoConnect: true,
          serverAddress: _activeServer?.origin,
        ),
        'system' => PortsPanel(api: api),
        'browser' => BrowserPanel(api: api),
        _ => _OverviewPanel(
          api: api,
          data: _status ?? {},
          onRefresh: _refreshStatus,
        ),
      },
    );
  }

  Future<void> _reorderDock(int oldIndex, int newIndex) async {
    setState(() {
      _dockOrder.insert(newIndex, _dockOrder.removeAt(oldIndex));
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('ui.dockOrder', _dockOrder);
  }

  void _updateDesktop(VoidCallback action) => setState(action);

  /// 桌面菜单里的「更换壁纸」：交给 AppState 处理（壁纸状态在那里）。
  Future<void> chooseWallpaper() async =>
      context.findAncestorStateOfType<_AppState>()?.chooseWallpaper();

  Future<void> resetWallpaper() async =>
      context.findAncestorStateOfType<_AppState>()?.resetWallpaper();

  void _openSettings() => showMacDialog<void>(
    context: context,
    builder: (_) => _SettingsDialog(
      server: _activeServer,
      version: _status?['serverVersion']?.toString(),
    ),
  );

  Future<void> _switchAdministrator() async {
    final api = _api;
    if (api == null) return;
    try {
      if (api.adminSession != null) await api.logoutAdministrator();
      if (mounted) await _administratorLogin();
    } catch (error) {
      if (mounted) _message('$error');
    }
  }

  Widget _applicationMenu({
    double iconSize = 30,
    VoidCallback? openServers,
  }) => MacMenuButton<VoidCallback>(
    tooltip: '应用菜单',
    onSelected: (action) => action(),
    entries: () => [
      MacMenuEntry.item(
        '我的服务器',
        onSelected: openServers ?? () => setState(() => _section = 'servers'),
      ),
      MacMenuEntry.item('系统设置', onSelected: _openSettings),
      const MacMenuEntry.divider(),
      MacMenuEntry.item(
        '切换管理员账号',
        enabled: _api != null,
        onSelected: _switchAdministrator,
      ),
      MacMenuEntry.item(
        '切换普通用户',
        enabled: _api?.adminUsername != null,
        onSelected: () async {
          try {
            await _api?.logoutAdministrator();
            if (mounted) setState(() {});
          } catch (error) {
            if (mounted) _message('$error');
          }
        },
      ),
      MacMenuEntry.item(
        '宿主机文件',
        enabled: _api?.adminUsername != null,
        onSelected: _managedHostFile,
      ),
      MacMenuEntry.item(
        '操作记录',
        enabled: _api?.adminUsername != null,
        onSelected: _administratorAudit,
      ),
      const MacMenuEntry.divider(),
      MacMenuEntry.item(
        '关于',
        onSelected: () =>
            showAboutDialog(context: context, applicationName: '星巡 AI 智能运维'),
      ),
    ],
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset(
            'assets/app_icon.png',
            width: iconSize,
            height: iconSize,
            semanticLabel: '应用菜单',
          ),
        ],
      ),
    ),
  );

  Widget _topBar() => Container(
    height: 76,
    padding: const EdgeInsets.symmetric(horizontal: 28),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface,
      border: const Border(bottom: BorderSide(color: Color(0xFFE1E6EF))),
    ),
    child: Row(
      children: [
        _applicationMenu(),
        const SizedBox(width: 24),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                _topNav('服务器管理', Icons.dns_outlined, true),
                _topNav('系统设置', Icons.settings_outlined, false),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _topNav(String title, IconData icon, bool servers) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: TextButton.icon(
      onPressed: servers
          ? () => setState(() => _section = 'servers')
          : _openSettings,
      icon: Icon(icon, size: 18),
      label: _UiLabel(title),
      style: TextButton.styleFrom(
        foregroundColor: servers
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.onSurfaceVariant,
        backgroundColor: servers
            ? Theme.of(context).colorScheme.primaryContainer
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
      ),
    ),
  );

  Widget _sidebar() => Container(
    width: _sidebarCollapsed ? 64 : 228,
    padding: EdgeInsets.fromLTRB(
      _sidebarCollapsed ? 6 : 12,
      12,
      _sidebarCollapsed ? 6 : 12,
      8,
    ),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface,
      border: const Border(right: BorderSide(color: Color(0xFFE0E6EF))),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: _sidebarCollapsed
              ? Alignment.center
              : Alignment.centerRight,
          child: IconButton(
            tooltip: _ui(context, _sidebarCollapsed ? '展开侧边栏' : '收起侧边栏'),
            onPressed: () =>
                setState(() => _sidebarCollapsed = !_sidebarCollapsed),
            icon: Icon(
              _sidebarCollapsed
                  ? Icons.keyboard_double_arrow_right
                  : Icons.keyboard_double_arrow_left,
              size: 19,
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: EdgeInsets.zero,
            children: [
              _sideButton('我的服务器', Icons.dns_outlined, 'servers'),
              _sideButton(
                'Monitor',
                Icons.dashboard_outlined,
                'overview',
                enabled: _activeServer != null,
              ),
              _sideButton(
                'Playground',
                Icons.forum_outlined,
                'playground',
                enabled: _activeServer != null,
              ),
              _sideButton(
                'Nginx 配置',
                Icons.settings_ethernet,
                'nginx',
                enabled: _activeServer != null,
              ),
              _sideButton(
                '文件管理',
                Icons.folder_open_outlined,
                'files',
                enabled: _activeServer != null,
              ),
              _sideButton(
                'Terminal',
                Icons.terminal,
                'shell',
                enabled: _activeServer != null,
              ),
              _sideButton(
                '容器与镜像',
                Icons.widgets_outlined,
                'docker',
                enabled: _activeServer != null,
              ),
              _sideButton(
                '浏览器',
                Icons.language,
                'browser',
                enabled: _activeServer != null,
              ),
              _sideButton(
                '系统配置',
                Icons.tune,
                'system',
                enabled: _activeServer != null,
              ),
            ],
          ),
        ),
        if (_activeServer != null && !_sidebarCollapsed)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              '${_ui(context, '当前服务器')}\n${_activeServer!.name.isEmpty ? _activeServer!.origin : _activeServer!.name}',
              style: const TextStyle(color: muted, fontSize: 12),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    ),
  );

  Widget _sideButton(
    String title,
    IconData icon,
    String section, {
    bool enabled = true,
  }) {
    final active = _section == section;
    void select() => setState(() {
      _section = section;
      if (section == 'playground') _playgroundServer = _api;
    });
    final style = TextButton.styleFrom(
      alignment: _sidebarCollapsed ? Alignment.center : Alignment.centerLeft,
      foregroundColor: active
          ? Theme.of(context).colorScheme.primary
          : Theme.of(context).colorScheme.onSurfaceVariant,
      backgroundColor: active
          ? Theme.of(context).colorScheme.primaryContainer
          : Colors.transparent,
      padding: EdgeInsets.symmetric(
        horizontal: _sidebarCollapsed ? 0 : 15,
        vertical: 14,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Semantics(
        selected: active,
        child: _sidebarCollapsed
            ? Tooltip(
                message: _ui(context, title),
                child: TextButton(
                  onPressed: enabled ? select : null,
                  style: style,
                  child: Icon(icon, size: 20),
                ),
              )
            : TextButton.icon(
                onPressed: enabled ? select : null,
                style: style,
                icon: Icon(icon, size: 20),
                label: Align(
                  alignment: Alignment.centerLeft,
                  child: _UiLabel(title),
                ),
              ),
      ),
    );
  }

  Widget _serverPage() => Padding(
    padding: const EdgeInsets.fromLTRB(32, 34, 32, 28),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _UiLabel(
                    '我的服务器',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 32,
                      color: ink,
                    ),
                  ),
                  SizedBox(height: 5),
                  _UiLabel(
                    '管理并连接你的服务器',
                    style: TextStyle(color: muted, fontSize: 17),
                  ),
                ],
              ),
            ),
            FilledButton.icon(
              onPressed: () => _editServer(),
              icon: const Icon(Icons.add),
              label: const _UiLabel('添加服务器'),
            ),
          ],
        ),
        const SizedBox(height: 28),
        if (_loading)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else if (_servers.isEmpty)
          const Expanded(child: Center(child: _EmptyServers()))
        else
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 1120
                    ? 3
                    : constraints.maxWidth >= 700
                    ? 2
                    : 1;
                return GridView.builder(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisExtent: 205,
                    crossAxisSpacing: 20,
                    mainAxisSpacing: 20,
                  ),
                  itemCount: _servers.length,
                  itemBuilder: (context, index) => _serverCard(_servers[index]),
                );
              },
            ),
          ),
        const _UiLabel(
          '服务器清单保存在本机。连接密钥默认仅保留在应用运行期间。',
          style: TextStyle(color: Color(0xFF8993A7), fontSize: 11),
        ),
      ],
    ),
  );

  Widget _serverCard(ServerProfile server) {
    final online = _online[server.id];
    return InkWell(
      borderRadius: BorderRadius.circular(15),
      onTap: () => _connect(server),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.dns_outlined,
                    size: 39,
                    color: Color(0xFF25477F),
                  ),
                  const SizedBox(width: 18),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          server.name.isEmpty ? server.origin : server.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 18,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          server.origin.replaceFirst(RegExp(r'^https?://'), ''),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFF566178),
                            fontFamily: 'monospace',
                            fontSize: 14,
                          ),
                        ),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    onSelected: (value) => value == 'edit'
                        ? _editServer(server)
                        : _removeServer(server),
                    itemBuilder: (context) => const [
                      PopupMenuItem(value: 'edit', child: _UiLabel('编辑服务器')),
                      PopupMenuItem(value: 'delete', child: _UiLabel('删除服务器')),
                    ],
                  ),
                ],
              ),
              const Spacer(),
              Row(
                children: [
                  Icon(
                    Icons.circle,
                    size: 11,
                    color: online == null
                        ? Colors.amber
                        : online
                        ? green
                        : const Color(0xFFADB6C4),
                  ),
                  const SizedBox(width: 9),
                  _UiLabel(
                    online == null
                        ? '检测中'
                        : online
                        ? '在线'
                        : '离线',
                    style: TextStyle(
                      color: online == true ? green : muted,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  _UiLabel(
                    _connectingId == server.id ? '正在连接…' : '点击连接管理',
                    style: const TextStyle(
                      color: brandBlue,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _workspace() {
    // 只有服务器概览保留页面横幅，其余工作区页面把纵向空间留给内容。
    final banner = _section == 'overview';
    return Padding(
      padding: EdgeInsets.fromLTRB(
        30,
        banner ? 28 : (_section == 'playground' ? 8 : 16),
        30,
        20,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (banner) ...[
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const _UiLabel(
                        'Monitor',
                        style: TextStyle(
                          fontSize: 26,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        '${_activeServer?.name.isNotEmpty == true ? _activeServer!.name : _activeServer?.origin ?? ''} · 本地客户端加密连接',
                        style: const TextStyle(color: muted),
                      ),
                    ],
                  ),
                ),
                TextButton.icon(
                  onPressed: () => setState(() => _section = 'servers'),
                  icon: const Icon(Icons.arrow_back),
                  label: const _UiLabel('返回服务器'),
                ),
              ],
            ),
            const SizedBox(height: 20),
          ],
          Expanded(
            child: Stack(
              key: ObjectKey(_api),
              fit: StackFit.expand,
              children: [
                Offstage(
                  offstage: _section != 'shell',
                  child: ExcludeFocus(
                    excluding: _section != 'shell',
                    child: _ShellPanel(
                      autoConnect: _section == 'shell',
                      serverAddress: _activeServer?.origin,
                      key: _shellKey,
                      api: _api!,
                      notify: _message,
                    ),
                  ),
                ),
                if (_playgroundServer == _api)
                  Offstage(
                    offstage: _section != 'playground',
                    child: ExcludeFocus(
                      excluding: _section != 'playground',
                      child: PlaygroundPanel(
                        key: ObjectKey(_api),
                        api: _api!,
                        notify: _message,
                      ),
                    ),
                  ),
                if (_section != 'shell' && _section != 'playground')
                  switch (_section) {
                    'files' => _FilesPanel(
                      key: ValueKey(
                        '${_api!.adminUsername}:$_fileIdentityGeneration',
                      ),
                      api: _api!,
                      notify: _message,
                    ),
                    'nginx' => _NginxPanel(
                      key: ValueKey(
                        '${_api!.adminUsername}:$_fileIdentityGeneration',
                      ),
                      api: _api!,
                    ),
                    'system' => PortsPanel(api: _api!),
                    'browser' => BrowserPanel(api: _api!),
                    'docker' => DockerPanel(api: _api!, notify: _message),
                    _ => _OverviewPanel(
                      api: _api!,
                      data: _status ?? const {},
                      onRefresh: _refreshStatus,
                    ),
                  },
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyServers extends StatelessWidget {
  const _EmptyServers();
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const Icon(Icons.dns_outlined, size: 45, color: Color(0xFF7C8BAD)),
      const SizedBox(height: 12),
      const _UiLabel(
        '还没有添加服务器',
        style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
      ),
      const SizedBox(height: 4),
      const _UiLabel(
        '点击右上角「添加服务器」，填写地址、端口和连接密钥。',
        style: TextStyle(color: muted),
      ),
    ],
  );
}

class _OverviewPanel extends StatelessWidget {
  final ServerApi api;
  const _OverviewPanel({
    required this.api,
    required this.data,
    required this.onRefresh,
  });
  final Map<String, dynamic> data;
  final VoidCallback onRefresh;

  String _bytes(dynamic value) {
    final number = value is num ? value.toDouble() : double.tryParse('$value');
    if (number == null || number <= 0) return '—';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var index = 0;
    var size = number;
    while (size >= 1024 && index < units.length - 1) {
      size /= 1024;
      index++;
    }
    return '${size.toStringAsFixed(size >= 10 ? 0 : 1)} ${units[index]}';
  }

  @override
  Widget build(BuildContext context) {
    final memory = data['memory'] as num?;
    final available = data['available'] as num?;
    final disk = data['disk'] as num?;
    final diskUsed = data['diskUsed'] as num?;
    final loads = data['load'] as List<dynamic>? ?? const [];
    final seconds = double.tryParse('${data['uptime'] ?? 0}')?.floor() ?? 0;
    final uptime =
        '${seconds ~/ 86400} 天 ${(seconds % 86400) ~/ 3600} 小时 ${(seconds % 3600) ~/ 60} 分';
    return RefreshIndicator(
      onRefresh: () async => onRefresh(),
      child: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          Row(
            children: [
              Expanded(
                child: _infoCard(
                  '主机名称',
                  '${data['host'] ?? '—'}',
                  Icons.dns_outlined,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: _infoCard(
                  '系统内核',
                  '${data['kernel'] ?? '—'}',
                  Icons.memory_outlined,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: _infoCard('运行时间', uptime, Icons.schedule_outlined),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _panel(
                  '系统负载',
                  _LoadPanel(key: ObjectKey(api), api: api, initial: loads),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: _panel(
                  '资源使用',
                  Column(
                    children: [
                      _resource(
                        '内存',
                        memory == null || available == null
                            ? null
                            : memory - available,
                        memory,
                      ),
                      const SizedBox(height: 22),
                      _resource('磁盘', diskUsed, disk),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          _NetworkPanel(key: ObjectKey(api), api: api),
        ],
      ),
    );
  }

  Widget _infoCard(String title, String value, IconData icon) => Card(
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Row(
        children: [
          Icon(icon, color: brandBlue, size: 25),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _UiLabel(
                  title,
                  style: const TextStyle(color: muted, fontSize: 12),
                ),
                const SizedBox(height: 4),
                Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Widget _panel(String title, Widget child) => Card(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
          ),
          const SizedBox(height: 16),
          child,
        ],
      ),
    ),
  );

  Widget _resource(String title, num? used, num? total) {
    final ratio = used == null || total == null || total <= 0
        ? null
        : (used / total).clamp(0, 1).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: _UiLabel(title)),
            Text(
              used == null || total == null
                  ? '—'
                  : '${_bytes(used)} / ${_bytes(total)}',
              style: const TextStyle(color: muted, fontSize: 12),
            ),
          ],
        ),
        const SizedBox(height: 9),
        LinearProgressIndicator(
          value: ratio,
          minHeight: 8,
          borderRadius: BorderRadius.circular(9),
          color: title == '磁盘' ? const Color(0xFF287E81) : brandBlue,
        ),
      ],
    );
  }
}

String _formatSize(num? bytes) {
  if (bytes == null) return '—';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// 内容会变化的文本：用普通 [Text] 渲染并配一个「复制」按钮。
///
/// macOS 上 SelectableText 会暴露成只读文本框语义节点，节点值变化时引擎的
/// 无障碍桥会调用 startEditing，而原生对象可能是 AXPlatformNodeCocoa，于是抛出
/// unrecognized selector 让进程 abort（flutter/flutter#196761、#197134，3.50
/// 回归）。静态文本仍可用 SelectableText，凡是会随运行变化的文本一律走这里。
class _CopyableText extends StatelessWidget {
  const _CopyableText(this.text, {this.style, this.maxHeight});

  final String text;
  final TextStyle? style;
  final double? maxHeight;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(
        child: maxHeight == null
            ? Text(text, style: style)
            : ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight!),
                child: SingleChildScrollView(child: Text(text, style: style)),
              ),
      ),
      IconButton(
        tooltip: _ui(context, '复制'),
        icon: const Icon(Icons.copy_outlined, size: 18),
        visualDensity: VisualDensity.compact,
        onPressed: () async {
          try {
            await Clipboard.setData(ClipboardData(text: text));
            if (context.mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: _UiLabel('已复制')));
            }
          } catch (error) {
            if (context.mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text('复制失败：$error')));
            }
          }
        },
      ),
    ],
  );
}
