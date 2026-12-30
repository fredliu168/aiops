import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart' show StringUtf8Pointer, Utf8, using;

import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audio_metadata_reader/audio_metadata_reader.dart'
    show readMetadata;
import 'package:cupertino_ui/cupertino_ui.dart'
    show CupertinoCheckbox, CupertinoSlidingSegmentedControl;
import 'package:flutter/foundation.dart'
    show
        Factory,
        SynchronousFuture,
        compute,
        defaultTargetPlatform,
        setEquals,
        visibleForTesting;
import 'package:flutter/gestures.dart'
    show
        HitTestResult,
        DragStartBehavior,
        PointerDownEvent,
        PointerScrollEvent,
        PointerMoveEvent,
        EagerGestureRecognizer;
import 'package:flutter/rendering.dart' show RenderMetaData, CustomPainter;

import 'package:dartssh2/dartssh2.dart' as ssh;
import 'package:crypto/crypto.dart' hide Hmac;
import 'package:cryptography/cryptography.dart';
import 'package:file_picker/file_picker.dart';
// ignore: deprecated_member_use
import 'package:material_ui/material_ui.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_svg/flutter_svg.dart' show SvgPicture;
import 'package:lunar/lunar.dart' show Solar;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simutil_h264/simutil_h264.dart';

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
    show MarkdownBody, MarkdownElementBuilder, MarkdownStyleSheet;
import 'package:markdown/markdown.dart' as md;
import 'package:pasteboard/pasteboard.dart';
import 'package:archive/archive_io.dart' show TarFileEncoder;
import 'package:flutter/services.dart'
    show
        rootBundle,
        MethodCall,
        MethodChannel,
        OptionalMethodChannel,
        StandardMessageCodec,
        FilteringTextInputFormatter,
        MouseCursor,
        MouseCursorSession,
        Clipboard,
        ClipboardData,
        kLinuxToPhysicalKey,
        kWindowsToPhysicalKey,
        LogicalKeyboardKey,
        KeyEvent,
        KeyDownEvent,
        KeyUpEvent,
        HardwareKeyboard;
import 'package:xterm/xterm.dart' as xt;

import 'archive_tool.dart';
import 'excel_file.dart';
import 'load_monitor.dart';
import 'local_mcp.dart';
import 'lan_client.dart';
import 'media_stream.dart';
import 'music_player.dart';
import 'network_monitor.dart';
import 'desktop_transport.dart';
import 'rdp_client.dart';
import 'vnc_client.dart';
import 'windows_browser.dart';

part 'file_editor.dart';
part 'file_pdf.dart';
part 'gallery_image.dart';
part 'image_browser.dart';
part 'music_folder.dart';
part 'music_panel.dart';
part 'server_gallery.dart';
part 'server_list.dart';
part 'ssh_dialog.dart';
part 'ssh_profile.dart';
part 'ssh_workspace.dart';
part 'server_dialog.dart';
part 'image_slideshow.dart';
part 'files_panel.dart';
part 'file_list.dart';
part 'file_quick_look.dart';
part 'file_thumbnails.dart';
part 'image_request.dart';
part 'file_sidebar.dart';
part 'file_toolbar.dart';
part 'docker_panel.dart';
part 'ports_panel.dart';
part 'port_mappings.dart';
part 'native_desktop_client.dart';
part 'remote_desktop.dart';
part 'desktop_viewer.dart';
part 'desktop_controls.dart';
part 'desktop_clipboard.dart';
part 'settings.dart';
part 'about_content.dart';
part 'account.dart';
part 'mcp_panel.dart';
part 'local_mcp_controller.dart';
part 'local_mcp_panel.dart';
part 'lan_panel.dart';
part 'system_panel.dart';
part 'linux_network_settings.dart';
part 'desktop_layout.dart';
part 'dock_apps.dart';
part 'desktop_calendar.dart';
part 'wallpaper_art.dart';
part 'desktop_windows.dart';
part 'window_minimize.dart';
part 'desktop_surface.dart';
part 'nginx_panel.dart';
part 'shell_panel.dart';
part 'playground_panel.dart';
part 'ssh_playground.dart';
part 'monitor_panel.dart';
part 'network_panel.dart';
part 'archive_panel.dart';
part 'excel_panel.dart';
part 'mac_menu.dart';
part 'mac_window.dart';
part 'mac_dialog.dart';
part 'clipboard_text_field.dart';
part 'browser_panel.dart';
part 'browser_tabs.dart';
part 'local_files.dart';
part 'load_panel.dart';
part 'cinema_sync.dart';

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
  bool dark = false, desktop = true;

  // A built-in preset ID, or the persistent path of an imported image.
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
        desktop = prefs.getBool('ui.desktop') ?? true;
        wallpaper = prefs.getString('ui.wallpaper');
      });
      _syncWindowTheme();
    }
  }

  void _syncWindowTheme() {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    const channel = OptionalMethodChannel('xingxun/window');
    unawaited(channel.invokeMethod<void>('setDarkMode', dark));
  }

  /// 选一张本地图片做壁纸：拷贝到应用支持目录后保存路径。
  ///
  /// 沙盒应用重启后原路径的授权可能失效，所以统一拷进应用容器。
  Future<void> chooseWallpaper() async {
    try {
      final picked = await FilePicker.pickFile(
        dialogTitle: '选择壁纸图片',
        type: FileType.image,
      );
      if (picked == null || !mounted) return;
      final source = File(picked.path ?? localPathFrom(picked.uri));
      final dir = await getApplicationSupportDirectory();
      final saved = await importWallpaper(source, dir, currentPath: wallpaper);
      // 复用此前导入的文件名时，丢弃 Flutter 缓存的旧图。
      await FileImage(File(saved)).evict();
      if (mounted) await selectWallpaper(saved);
    } catch (error) {
      if (!mounted) return;
      final messenger = scaffoldMessengerKey.currentState;
      messenger?.showSnackBar(SnackBar(content: Text('更换壁纸失败：$error')));
    }
  }

  Future<void> resetWallpaper() => selectWallpaper(null);

  Future<void> selectWallpaper(String? value) async {
    if (!desktop && value != null) {
      unawaited(changeAppearance(desktopStyle: true));
    }
    setState(() => wallpaper = value);
    final prefs = await SharedPreferences.getInstance();
    if (value == null) {
      await prefs.remove('ui.wallpaper');
    } else {
      await prefs.setString('ui.wallpaper', value);
    }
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
    if (night != null) _syncWindowTheme();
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
    builder: (_, child) =>
        _Appearance(desktop: desktop, wallpaper: wallpaper, child: child!),
    home: DesktopHome(createApi: widget.createApi),
  );
}

// Notify both the home route and settings overlay when the selection changes.
class _Appearance extends InheritedWidget {
  const _Appearance({
    required this.desktop,
    required this.wallpaper,
    required super.child,
  });
  final bool desktop;
  final String? wallpaper;
  static _Appearance? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_Appearance>();
  @override
  bool updateShouldNotify(_Appearance old) =>
      desktop != old.desktop || wallpaper != old.wallpaper;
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
  Uri endpoint(String path) =>
      Uri.parse(origin.replaceFirst(RegExp(r'/+$'), '') + path);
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
  Uri get _origin => Uri.parse(profile.origin);
  Uri _endpoint(String path) => profile.endpoint(path);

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
    final request = await _ImageRequest.post(_http, _endpoint(path));
    request.headers.contentType = ContentType.json;
    if (body != null) request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    final bytes = await _ImageRequest.body(
      response,
    ).fold<BytesBuilder>(BytesBuilder(), (buffer, part) => buffer..add(part));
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
    final request = await _http.getUrl(_endpoint('/health'));
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode == 200;
  }

  Future<dynamic> call(
    Map<String, Object?> operation, {
    String prefix = '',
  }) async {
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
      throw StateError(
        '连接阶段：$stage\n目标：${_origin.host}:${_origin.port}\nHTTPS 证书校验失败：${error.message}',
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

  static final _mappings = Expando<PortMappings>();
  PortMappings get portMappings => _mappings[this] ??= PortMappings(this);

  void close() {
    _mappings[this]?.close();
    _http.close(force: true);
  }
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
    return Uri.parse('file:///${uri.scheme.toUpperCase()}:${uri.path}')
        .toFilePath(windows: true);
  }
  return uri.toString();
}

/// 把选中的图片复制到 [dir]，返回持久路径。
///
/// 沙盒应用在重启后不一定还有原文件所在目录的授权，所以壁纸要拷进
/// 应用自己的容器目录里。
Future<String> importWallpaper(
  File source,
  Directory dir, {
  String? currentPath,
}) async {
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
        'bmp',
      }.contains(extension)
      ? extension
      : 'png';
  // 交替使用两个文件名，避免覆盖当前显示的文件，也让桌面和缩略图重新加载。
  var target = File.fromUri(dir.uri.resolve('wallpaper.$safe'));
  if (target.path == currentPath?.replaceAll('/', Platform.pathSeparator)) {
    target = File.fromUri(dir.uri.resolve('wallpaper-alt.$safe'));
  }
  if (!await target.exists() ||
      !await FileSystemEntity.identical(source.path, target.path)) {
    await source.copy(target.path);
  }
  return target.path;
}

class DesktopHome extends StatefulWidget {
  const DesktopHome({super.key, this.createApi = ServerApi.new});
  final ServerApi Function(ServerProfile, String) createApi;

  @override
  State<DesktopHome> createState() => _DesktopHomeState();
}

const _secureStorage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);

class _DesktopHomeState extends State<DesktopHome> with WidgetsBindingObserver {
  static const _profilesKey = 'xingxun.desktop.servers.v1';
  final _ephemeralKeys = <String, String>{};
  final _pendingKeyReads = <String, Future<String?>>{};
  final _online = <String, bool?>{};
  List<ServerProfile> _servers = [];
  List<SshProfile> _sshProfiles = [];
  late final _localMcp = _LocalMcpController(
    context: () => mounted ? context : null,
    active: () => _activeSsh,
  );
  ServerProfile? _activeServer;
  ServerApi? _api;
  _SshWorkspace? get _activeSsh =>
      _api is _SshWorkspace ? _api as _SshWorkspace : null;
  _AdminSession? _administrator;
  Timer? _adminExpiry;
  Map<String, dynamic>? _status;
  String _section = 'servers';
  bool _sidebarCollapsed = false;
  bool _appsVisible = false;
  Set<String> _grouped = {'music', 'image-viewer', 'remote-desktop'};
  List<String> _dockOrder = _defaultDockOrder();
  final _desktopWindows = GlobalKey<_DesktopWindowsState>();
  final _openSections = ValueNotifier<Set<String>>({});
  MusicPlayer? _music;
  ServerApi? _playgroundServer;
  var _shellKey = GlobalKey<_ShellPanelState>();
  bool _loading = true;
  String? _connectingId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    installCinemaSyncChannel();
    _loadServers();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_verifyAdministrator());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _closeFloatingEditors();
    _releaseConnection();
    _localMcp.dispose();
    _ephemeralKeys.clear();
    _openSections.dispose();
    super.dispose();
  }

  // The old connection is only retained long enough to revoke its own session.
  void _releaseConnection() {
    _closeMusic();
    _closeMediaPlayers();
    final previous = _api;
    if (previous != null) ServerApi._mappings[previous]?.close();
    final admin = _administrator;
    _adminExpiry?.cancel();
    _administrator = null;
    _api = null;
    _activeServer = null;
    _status = null;
    if (admin != null) {
      unawaited(admin.logout().whenComplete(admin.api.close));
    } else {
      previous?.close();
    }
  }

  Future<void> _loadServers() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final savedOrder = preferences.getStringList('ui.dockOrder') ?? [];
      final defaults = [..._dockOrder];
      final grouped = preferences.getStringList('ui.dockApps');
      if (grouped != null) {
        _grouped = grouped
            .where((id) => id != _dockAppsId && defaults.contains(id))
            .toSet();
      }
      final order = {
        ...savedOrder.where(defaults.contains),
        ...defaults,
      }.toList();
      if (!savedOrder.contains(_dockAppsId)) {
        // 旧版没有把 Apps 图标记进顺序，默认放到 Dock 从左数第二格。
        order.remove(_dockAppsId);
        final first = order.indexWhere((id) => !_grouped.contains(id));
        order.insert(first + 1, _dockAppsId);
      }
      _dockOrder = order;

      final encoded = preferences.getString(_profilesKey);
      if (encoded != null) {
        final rows = jsonDecode(encoded) as List<dynamic>;
        _servers = rows
            .map((row) => ServerProfile.fromJson(row as Map<String, dynamic>))
            .toList();
      }
      _sshProfiles = SshProfile._load(preferences);
      if (mounted) _localMcp.updateProfiles(_sshProfiles);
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

  Future<String?> _secretFor(ServerProfile server) async {
    final id = server.id;
    final cached = _ephemeralKeys[id];
    if (cached != null || !server.rememberSecret) return cached;

    // 连接与编辑共享同一次授权。只在当前会话复用成功读取的密钥。
    return _pendingKeyReads.putIfAbsent(id, () async {
      try {
        final key = await _secureStorage.read(key: 'server-key-$id');
        if (key == null || !mounted || !_servers.contains(server)) return null;
        return _ephemeralKeys.putIfAbsent(id, () => key);
      } finally {
        _pendingKeyReads.remove(id);
      }
    });
  }

  Future<void> _probe(ServerProfile server) async {
    if (!mounted) return;
    setState(() => _online[server.id] = null);
    ServerApi? api;
    try {
      // GET /health 是公开接口。仅为满足构造函数的长度要求传入占位值。
      api = widget.createApi(server, List.filled(64, '0').join());
      final online = await api.checkHealth();
      if (mounted) setState(() => _online[server.id] = online);
    } catch (_) {
      if (mounted) setState(() => _online[server.id] = false);
    } finally {
      api?.close();
    }
  }

  Future<void> _editServer({
    ServerProfile? existing,
    bool missingKey = false,
  }) async {
    String? initialKey;
    if (existing != null && !missingKey) {
      try {
        initialKey = await _secretFor(existing);
      } catch (error) {
        _message('读取本机安全存储失败：$error');
        return;
      }
    }
    if (!mounted || (existing != null && !_servers.contains(existing))) return;
    final result = await showMacDialog<ServerProfile>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _ServerDialog(
        existing: existing,
        initialKey: initialKey,
        isDuplicate: (origin) => _servers.any(
          (item) => item.origin == origin && item.id != existing?.id,
        ),
        saveKey: (profile, key) async {
          final id = profile.id;
          if (profile.rememberSecret) {
            if (existing?.rememberSecret != true || initialKey != key) {
              await _secureStorage.write(key: 'server-key-$id', value: key);
            }
          } else if (existing?.rememberSecret == true) {
            await _secureStorage.delete(key: 'server-key-$id');
          }
          if (dialogContext.mounted) _ephemeralKeys[id] = key;
        },
      ),
    );
    if (result != null && mounted) {
      final active = _activeServer;
      if (active != null && active.id == result.id) {
        final changedConnection =
            active.origin != result.origin ||
            active.caData != result.caData ||
            active.caCertPath != result.caCertPath ||
            active.allowInvalidCertificate != result.allowInvalidCertificate ||
            initialKey != _ephemeralKeys[result.id];
        if (changedConnection) {
          _closeFloatingEditors();
          _releaseConnection();
          _section = 'servers';
        } else {
          _activeServer = result;
        }
      }
      setState(() {
        _servers.removeWhere((server) => server.id == result.id);
        _servers.add(result);
      });
      await _saveServers();
      _probe(result);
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
    if (server.rememberSecret) {
      try {
        await _secureStorage.delete(key: 'server-key-${server.id}');
      } catch (error) {
        _message('删除本机保存的密钥失败：$error');
        return;
      }
    }
    if (!mounted) return;
    _ephemeralKeys.remove(server.id);
    if (_activeServer?.id == server.id) {
      _closeFloatingEditors();
      _releaseConnection();
      _section = 'servers';
    }
    setState(() {
      _servers.removeWhere((item) => item.id == server.id);
      _online.remove(server.id);
    });
    await _saveServers();
  }

  bool get _windowsHost =>
      _status?['platform'] == 'windows' && _status?['desktopOnly'] == true;

  void _activate(
    ServerProfile server,
    ServerApi api,
    Map<String, dynamic> result, {
    String section = 'files',
  }) {
    _closeFloatingEditors();
    _releaseConnection();
    setState(() {
      _api = api;
      _shellKey = GlobalKey<_ShellPanelState>();
      _activeServer = server;
      _status = result;
      if (_windowsHost) api.portMappings.desktop._useWindowsHost();
      _section = _windowsHost ? 'remote-desktop' : section;
    });
  }

  Future<void> _openSsh(int index, {bool edit = false, String? host}) async {
    if (_connectingId != null) return;
    final api = await showDialog<_SshWorkspace>(
      context: context,
      barrierDismissible: false,
      builder: (_) => SshDialog(
        initialIndex: index,
        initialHost: host,
        connectOnOpen: !edit && index >= 0 && _sshProfiles[index].hasPassword,
        onSaved: (rows) {
          if (!mounted) return;
          _localMcp.updateProfiles(rows);
          setState(() => _sshProfiles = rows);
        },
      ),
    );
    if (api == null) return;
    if (!mounted) {
      api.close();
      return;
    }
    setState(() => _connectingId = api.sourceId);
    try {
      final result = await api
          .call({'op': 'serverstatus'})
          .timeout(const Duration(seconds: 20));
      if (!mounted) {
        api.close();
        return;
      }
      _activate(api.profile, api, result as Map<String, dynamic>);
    } catch (e) {
      if (!mounted) {
        api.close();
        return;
      }
      _activate(api.profile, api, {}, section: 'shell');
      _message('SSH 已登录，工作区需要 Python 3，已打开终端。$e');
    } finally {
      if (mounted) setState(() => _connectingId = null);
    }
    unawaited(
      api.client.done.then<void>((_) {}, onError: (Object _) {}).whenComplete(
        () {
          if (mounted && identical(_api, api)) {
            _closeFloatingEditors();
            _releaseConnection();
            setState(() => _section = 'servers');
            _message('SSH 连接已断开');
          }
        },
      ),
    );
  }

  Future<void> _connect(ServerProfile server) async {
    if (_connectingId != null) return;
    setState(() => _connectingId = server.id);
    ServerApi? api;
    try {
      final key = await _secretFor(server);
      if (!mounted || !_servers.contains(server)) return;
      if (key == null) {
        await _editServer(existing: server, missingKey: true);
        return;
      }
      api = widget.createApi(server, key);
      final result =
          await api
                  .call({'op': 'serverstatus'})
                  .timeout(const Duration(seconds: 30))
              as Map<String, dynamic>;
      if (!mounted || !_servers.contains(server)) {
        api.close();
        return;
      }
      _activate(server, api, result);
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
      _message(error.toString().replaceFirst('Bad state: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final appearance = _Appearance.of(context);
    final desktop = appearance?.desktop ?? false;
    final content = Column(
      children: [
        _topBar(),
        Expanded(
          child: Row(
            children: [
              if (!desktop) _sidebar(),
              Expanded(
                child: _section == 'music' && _activeServer == null
                    ? _musicPanel()
                    : _section == 'servers' || _activeServer == null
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
            child: RepaintBoundary(
              child: _DesktopWallpaper(path: appearance?.wallpaper),
            ),
          ),
          Column(
            children: [
              _desktopMenuBar(),
              Expanded(
                child: _DesktopWindows(
                  key: _desktopWindows,
                  openSections: _openSections,
                  section: _section,
                  api: _api,
                  builder: _desktopPanel,
                  onQuitMusic: _closeMusic,
                  onOpenServers: () => _openSection('servers'),
                ),
              ),
              ListenableBuilder(
                listenable: Listenable.merge([
                  _openSections,
                  _editorDock,
                  _mediaPlayers,
                ]),
                builder: (_, _) => _desktopDock(),
              ),
            ],
          ),
          if (_appsVisible)
            Positioned(
              bottom: 98,
              left: 0,
              right: 0,
              child: Center(
                child: ListenableBuilder(
                  listenable: _openSections,
                  builder: (_, _) => _appsPanel(),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _fileManager(ServerApi api) {
    final files = _FilesPanel(api: api, notify: _message);
    if (defaultTargetPlatform != TargetPlatform.windows) return files;
    final theme = Theme.of(context);
    return Theme(
      data: theme.copyWith(
        textTheme: theme.textTheme.apply(
          fontFamily: 'Segoe UI',
          fontFamilyFallback: const [
            'Microsoft YaHei UI',
            'Microsoft YaHei',
            'sans-serif',
          ],
        ),
      ),
      child: files,
    );
  }

  Widget _serverGallery(ServerApi api, {GalleryAlbum? gallery}) {
    final server = _activeServer!;
    return ServerGalleryPanel(
      key: ObjectKey(api),
      api: api,
      initialAlbum: gallery,
      serverName: server.name.isEmpty ? server.origin : server.name,
    );
  }

  Widget _desktopPanel(_DesktopWindow window) {
    final section = window.section;
    final api = _api;
    if (section == 'remote-desktop' && api != null) {
      return _DesktopDialog(
        api.portMappings.desktop,
        direct: window.direct,
        viewportKey: window.remoteViewport,
        closeWindow: () =>
            _desktopWindows.currentState?.quitSection('remote-desktop'),
      );
    }
    if (section == 'system') return _systemPanel();
    if (section == 'music') return _musicPanel();
    if (section == 'image-viewer') {
      final gallery = window.gallery;
      if (api != null) return _serverGallery(api, gallery: gallery);
      if (gallery != null) {
        return ImageBrowserPanel(
          key: ObjectKey(gallery),
          initialImages: gallery.images,
          initialIndex: gallery.index,
          startInGrid: gallery.startInGrid,
        );
      }
    }
    if (section == 'servers' || api == null) return _serverPage();
    return Padding(
      padding:
          const {
            'shell',
            'files',
            'docker',
            'nginx',
            'overview',
            'playground',
          }.contains(section)
          ? EdgeInsets.zero
          : const EdgeInsets.all(8),
      child: switch (section) {
        'files' => _fileManager(api),
        'docker' => DockerPanel(api: api, notify: _message),
        'nginx' => _NginxPanel(api: api),
        'playground' => PlaygroundPanel(api: api, notify: _message),
        'shell' => _ShellPanel(
          api: api,
          notify: _message,
          autoConnect: true,
          serverAddress: _activeServer?.origin,
        ),
        'browser' => BrowserPanel(api: api),
        _ => _OverviewPanel(
          key: ObjectKey(api),
          api: api,
          data: _status ?? {},
          onRefresh: _refreshStatus,
        ),
      },
    );
  }

  Widget _systemPanel({_SettingsPage initial = _SettingsPage.mcp}) =>
      _SystemPanel(
        key: ObjectKey(_api),
        initial: _windowsHost && initial == _SettingsPage.mcp
            ? _SettingsPage.general
            : initial,
        localMcp: _localMcp,
        onLanSsh: (host) => _openSsh(-1, host: host),
        active: _activeServer,
        servers: _servers,
        api: _windowsHost ? null : _api,
        version: _status?['serverVersion']?.toString(),
      );

  void _updateDesktop(VoidCallback action) => setState(action);

  /// 桌面菜单里的「更换壁纸」：交给 AppState 处理（壁纸状态在那里）。
  Future<void> chooseWallpaper() async =>
      context.findAncestorStateOfType<_AppState>()?.chooseWallpaper();

  Future<void> resetWallpaper() async =>
      context.findAncestorStateOfType<_AppState>()?.resetWallpaper();

  void _openSettings() => showMacDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: .06),
    builder: (dialog) => _MacPanelWindow(
      title: _ui(dialog, '设置'),
      size: const Size(830, 610),
      frameKey: const ValueKey('settings-window'),
      trailing: _MacDialogAction(
        child: FilledButton(
          onPressed: () => Navigator.of(dialog).pop(),
          style: FilledButton.styleFrom(
            backgroundColor: _settingsBlue,
            foregroundColor: Colors.white,
            textStyle: Theme.of(dialog).textTheme.labelLarge
                ?.copyWith(fontSize: 13, letterSpacing: 0),
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(56, 26),
            padding: const EdgeInsets.symmetric(horizontal: 12),
          ),
          child: const _UiLabel('完成'),
        ),
      ),
      child: _systemPanel(initial: _SettingsPage.appearance),
    ),
  );

  Widget _applicationMenu({double iconSize = 30}) {
    const icon = AssetImage('assets/app_icon.png');
    final label = _ui(context, '应用菜单');
    return MacMenuButton<VoidCallback>(
      tooltip: label,
      entries: () => [
        MacMenuEntry.item(
          _ui(context, '我的服务器'),
          onSelected: () => _openSection('servers'),
        ),
        MacMenuEntry.item(_ui(context, '系统设置'), onSelected: _openSettings),
        if (!_windowsHost) ...[
          const MacMenuEntry.divider(),
          ..._accountMenuEntries(),
        ],
        const MacMenuEntry.divider(),
        MacMenuEntry.item(
          _ui(context, '关于'),
          onSelected: () => showMacDialog<void>(
            context: context,
            barrierColor: Colors.transparent,
            builder: (context) => _MacPanelWindow(
              frameKey: const ValueKey('about-window'),
              title: _english(context) ? 'Xingxun' : '星巡',
              size: const Size(680, 422),
              child: const _AboutContent(),
            ),
          ),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        child: Image(
          image: icon,
          width: iconSize,
          height: iconSize,
          filterQuality: FilterQuality.medium,
          semanticLabel: label,
        ),
      ),
    );
  }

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
        const SizedBox(width: 18),
        const _SidebarCalendarClock(),
        const SizedBox(width: 20),
        if (_api != null && !_windowsHost) _accountButton(),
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
              if (_windowsHost) ...[
                _sideButton('远程桌面', Icons.desktop_windows, 'remote-desktop'),
                _sideButton('音乐播放器', Icons.music_note_rounded, 'music'),
              ] else ...[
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
                  '图片浏览',
                  Icons.photo_library_outlined,
                  'image-viewer',
                  enabled: _activeServer != null,
                ),
                _sideButton('音乐播放器', Icons.music_note_rounded, 'music'),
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
              ],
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

  Widget _serverPage() => _ServerList(
    servers: _servers,
    loading: _loading,
    online: _online,
    connecting: _connectingId,
    add: () => _editServer(),
    edit: (server) => _editServer(existing: server),
    remove: _removeServer,
    connect: _connect,
    sshProfiles: _sshProfiles,
    sshConnect: _openSsh,
    sshEdit: (index) => _openSsh(index, edit: true),
    activeSshId: _activeSsh?.sourceId,
    sshDisconnect: () {
      _closeFloatingEditors();
      _releaseConnection();
      setState(() => _section = 'servers');
    },
    refresh: () {
      for (final server in _servers) {
        unawaited(_probe(server));
      }
    },
  );

  Widget _workspace() {
    if (_section == 'remote-desktop') {
      return _DesktopDialog(
        _api!.portMappings.desktop,
        key: ObjectKey(_api),
        closeWindow: () => setState(() => _section = 'servers'),
        showToolbar: true,
      );
    }
    // 只有服务器概览保留页面横幅，其余工作区页面把纵向空间留给内容。
    final banner = _section == 'overview';
    return Padding(
      padding: EdgeInsets.fromLTRB(
        30,
        _section == 'playground' ? 8 : 16,
        30,
        20,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (banner)
            _MonitorBanner(
              server: _activeServer!,
              onBack: () => setState(() => _section = 'servers'),
            ),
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
                    'files' => _fileManager(_api!),
                    'image-viewer' => _serverGallery(_api!),
                    'music' => _musicPanel(),
                    'nginx' => _NginxPanel(key: ObjectKey(_api), api: _api!),
                    'system' => _systemPanel(),
                    'browser' => BrowserPanel(api: _api!),
                    'docker' => DockerPanel(api: _api!, notify: _message),
                    _ => _OverviewPanel(
                      key: ValueKey(_api),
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
