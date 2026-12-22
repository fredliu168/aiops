part of 'main.dart';

enum DesktopProtocol {
  rdp(3389),
  vnc(5900),
  mac(0),
  linux(0),
  windows(0);

  const DesktopProtocol(this.port);
  final int port;
  bool get native => port == 0;
  String get label => switch (this) {
    windows => 'Windows',
    linux => 'Linux',
    _ => name.toUpperCase(),
  };
}

/// One meter per connection. The two toolbars share its latest sample, and a
/// replacement stream can warm up without adding traffic to the active one.
class DesktopTraffic extends ValueNotifier<({double down, double up})> {
  DesktopTraffic({Duration Function()? clock})
    : _clock = clock ?? (Stopwatch()..start()).elapsedGetter,
      super((down: 0, up: 0)) {
    _last = _clock();
    _timer = Timer.periodic(const Duration(seconds: 1), _sample);
  }

  final Duration Function() _clock;
  late Duration _last;
  late final Timer _timer;
  int _received = 0, _sent = 0;

  void record({int received = 0, int sent = 0}) {
    _received += received;
    _sent += sent;
  }

  void _sample(Timer _) {
    final now = _clock();
    final micros = (now - _last).inMicroseconds;
    if (micros <= 0) return;
    final scale = Duration.microsecondsPerSecond / micros;
    _last = now;
    final rate = (down: _received * scale, up: _sent * scale);
    _received = _sent = 0;
    value = rate;
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }
}

// A ticket's hello describes capture settings, but capture can still fail.
// Own the decoder output until this stream is either promoted or discarded.
class _DesktopStream {
  _DesktopStream(this.client) {
    unawaited(_run());
  }

  final NativeDesktopClient client;
  final _firstImage = Completer<void>();
  ui.Image? image;
  Object? failure;
  VoidCallback? onChanged;
  VoidCallback? onEnded;
  bool pictureReady = false;
  int _shown = 0;
  int _sampledPackets = 0;
  bool decoderStalled = false;

  Future<void> _run() async {
    try {
      await client.run(_render);
    } catch (error) {
      failure = error;
    } finally {
      client.close();
      if (!_firstImage.isCompleted) _firstImage.complete();
      onEnded?.call();
      onChanged?.call();
    }
  }

  Future<void> _render(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      if (client._closed) {
        frame.image.dispose();
        return;
      }
      image?.dispose();
      image = frame.image;
      if (!_firstImage.isCompleted) _firstImage.complete();
      onChanged?.call();
    } finally {
      codec.dispose();
    }
  }

  Future<void> waitForPicture() => _waitForPicture().timeout(
    const Duration(seconds: 6),
    onTimeout: () => throw StateError('等待远程桌面画面超时'),
  );

  Future<void> _waitForPicture() async {
    final decoder = client._decoder;
    if (decoder == null) {
      await _firstImage.future;
    } else {
      // framesShown counts textures actually sampled by Flutter. A submitted
      // access unit alone doesn't mean the decoder produced a picture.
      var polls = 0;
      while (!client._closed) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (client._closed) break;
        _sampledPackets = client._videoPackets;
        _shown = await decoder.framesShown();
        if (_shown > 0) break;
        if (++polls == 10) client._requestKeyFrame();
      }
    }
    if (client._closed) throw failure ?? StateError('远程桌面连接已断开');
    pictureReady = true;
  }

  // A live socket may keep delivering H.264 data after the texture has
  // stopped updating. Do not use a lack of traffic as evidence of a stall:
  // ScreenCaptureKit legitimately goes idle on a static desktop.
  Future<void> watchTexture() async {
    final decoder = client._decoder;
    if (decoder == null) return;
    var missed = 0;
    while (!client._closed) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final packets = client._videoPackets;
      if (client._closed || packets == _sampledPackets) continue;
      try {
        final shown = await decoder.framesShown().timeout(
          const Duration(seconds: 1),
        );
        if (shown > _shown) {
          _shown = shown;
          _sampledPackets = packets;
          missed = 0;
          continue;
        }
      } catch (_) {
        // Retry the probe before giving up on the decoder.
      }
      if (client._closed) return;
      missed++;
      if (missed == 2) client._requestKeyFrame();
      if (missed >= 4) {
        decoderStalled = true;
        failure = StateError('远程画面停止刷新');
        client.close();
        return;
      }
    }
  }

  void close() {
    onChanged = null;
    onEnded = null;
    client.close();
    if (!_firstImage.isCompleted) _firstImage.complete();
    image?.dispose();
    image = null;
  }
}

class RemoteDesktopSession extends ChangeNotifier {
  RemoteDesktopSession(this.api);
  final ServerApi api;
  BrowserProxyServer? _proxy;
  _DesktopStream? _stream;
  _DesktopStream? _pending;
  NativeDesktopSettings _settings = const NativeDesktopSettings();
  bool _windowsHost = false;

  void _useWindowsHost() {
    _windowsHost = true;
    protocol = DesktopProtocol.windows;
    remote = 0;
  }

  String _settingsKey(DesktopProtocol type) =>
      '${type.name}Desktop.${api.profile.id}.${api.profile.origin}';

  Timer? _retryTimer;
  Future<void>? _recovery;
  int _retries = 0;
  bool get _reconnecting => _busy || _retryTimer != null;

  void _activate(_DesktopStream stream) {
    _stream = stream;
    final uptime = Stopwatch()..start();
    stream.onEnded = () {
      if (_stream != stream) return;
      // Cap rapid disconnect/reconnect loops, but give a stable session a
      // fresh retry budget when a later network outage occurs.
      if (uptime.elapsed >= const Duration(seconds: 30)) _retries = 0;
      _scheduleRecovery();
    };
    unawaited(_monitorPicture(stream));
  }

  Future<void> _monitorPicture(_DesktopStream stream) async {
    try {
      if (!stream.pictureReady) await stream.waitForPicture();
      if (_stream == stream) await stream.watchTexture();
    } catch (e) {
      if (_stream != stream || stream.client._closed) return;
      stream.failure = e;
      stream.client.close();
      _scheduleRecovery();
    }
  }

  void _scheduleRecovery() {
    final source = _stream;
    if (source == null || !source.client._closed || _closed || _reconnecting) {
      return;
    }
    const delays = [400, 1200, 3000];
    if (_retries >= delays.length) return;
    _retryTimer = Timer(Duration(milliseconds: delays[_retries++]), () {
      _retryTimer = null;
      if (_stream == source) _startRecovery();
    });
    notifyListeners();
  }

  void _startRecovery() {
    _recovery = _recover().whenComplete(() => _recovery = null);
  }

  Future<void> _recover() async {
    try {
      await _replaceNative(_settings, recovering: true);
    } catch (e) {
      // The replacement's finally block schedules another bounded attempt.
      if (_stream?.client._closed == true) {
        _stream?.failure = e;
        notifyListeners();
      }
    }
  }

  void _retryNow() {
    if (_reconnecting || _stream?.client._closed != true) return;
    _retries = 0;
    _startRecovery();
  }

  Future<void> changeNativeSettings(NativeDesktopSettings value) async {
    // A user can press Apply while an automatic recovery is getting its
    // first picture. Serialize the operations so the user's choice wins.
    final recovery = _recovery;
    if (recovery != null) await recovery;
    await _replaceNative(value, recovering: false);
  }

  // A new ticket is required for each attempt. Keep the current picture
  // and input route live until the replacement produces a usable frame.
  Future<void> _replaceNative(
    NativeDesktopSettings value, {
    required bool recovering,
  }) async {
    final previous = _stream;
    if (previous == null || _closed) return;
    final offline = previous.client._closed;
    if (!offline && value == _settings) return;
    if (_busy) throw StateError('正在重新连接远程桌面');
    if (!offline && previous.client._transferring) {
      throw StateError('请等待文件传输完成');
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!recovering) _retries = 0;
    _busy = true;
    notifyListeners();
    try {
      // Drop straight to JPEG after an empty initial stream. For a live
      // settings change, keep the immediate second attempt as a fallback.
      final codecs = recovering
          ? [previous.pictureReady && !previous.decoderStalled && _retries <= 1]
          : [true, false];
      for (final (index, allowH264) in codecs.indexed) {
        try {
          final connecting = NativeDesktopClient.connect(
            api,
            platform: protocol,
            settings: value,
            allowH264: allowH264,
          );
          final client = await connecting.timeout(
            const Duration(seconds: 15),
            onTimeout: () {
              // A late WebSocket must never outlive this attempt.
              unawaited(
                connecting.then<void>((c) => c.close(), onError: (_) {}),
              );
              throw StateError('远程桌面重连超时');
            },
          );
          if (_stream != previous) {
            client.close();
            return;
          }
          final next = _pending = _DesktopStream(client);
          notifyListeners();
          await next.waitForPicture();
          if (_stream != previous) return;
          break;
        } catch (_) {
          if (_stream != previous) return;
          _pending?.close();
          _pending = null;
          if (index == codecs.length - 1) rethrow;
          notifyListeners();
        }
      }
      if (!previous.client._closed && previous.client._transferring) {
        throw StateError('请等待文件传输完成');
      }
      _activate(_pending!);
      _pending = null;
      _settings = value;
      notifyListeners();
      previous.close();
      if (recovering) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_settingsKey(protocol), value.encode());
    } finally {
      _pending?.close();
      _pending = null;
      _busy = false;
      _scheduleRecovery();
      notifyListeners();
    }
  }

  bool _closed = false;
  bool _busy = false;
  String? error;
  DesktopProtocol protocol = DesktopProtocol.vnc;
  int remote = DesktopProtocol.vnc.port;
  bool get secure => api._origin.scheme == 'https';
  String? get address => _proxy == null ? null : '127.0.0.1:${_proxy!.port}';
  NativeDesktopClient? get native => _stream?.client;
  DesktopTraffic? get traffic =>
      native?._closed == true ? null : native?.traffic ?? _proxy?.traffic;
  bool get connected => _proxy != null || _stream != null;

  Future<void> start(
    DesktopProtocol type,
    int port, {
    NativeDesktopSettings settings = const NativeDesktopSettings(),
  }) async {
    if (_closed || _busy || !secure || connected) {
      throw StateError('Invalid remote desktop session or port');
    }
    if (_windowsHost &&
        type != DesktopProtocol.windows &&
        (type != DesktopProtocol.rdp || port != type.port)) {
      throw StateError('此服务端仅支持 Windows 原生桌面和本机 RDP 3389');
    }
    if (!type.native && (port < 1 || port > 65535)) {
      throw StateError('Invalid remote desktop session or port');
    }
    _busy = true;
    error = null;
    notifyListeners();
    if (type.native) {
      try {
        final client = await NativeDesktopClient.connect(
          api,
          platform: type,
          settings: settings,
        );
        if (_closed) {
          client.close();
          return;
        }
        protocol = type;
        remote = port;
        _settings = settings;
        _activate(_DesktopStream(client));
      } finally {
        _busy = false;
        notifyListeners();
      }
      return;
    }
    late final BrowserProxyServer proxy;
    proxy = BrowserProxyServer(
      api,
      traffic: DesktopTraffic(),
      onError: (message) {
        if (_proxy != proxy) return;
        error = message;
        notifyListeners();
      },
    );
    try {
      await proxy._listenForMapping(0, port);
      if (_closed) {
        await proxy.close();
        return;
      }
      protocol = type;
      remote = port;
      _proxy = proxy;
    } catch (_) {
      await proxy.close();
      rethrow;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retries = 0;
    final oldProxy = _proxy;
    final oldNative = _stream;
    _pending?.close();
    _pending = null;
    _proxy = null;
    _stream = null;
    error = null;
    notifyListeners();
    oldNative?.close();
    await oldProxy?.close();
  }

  void close() {
    _closed = true;
    unawaited(stop());
  }
}

class _DesktopResolution {
  const _DesktopResolution(this.width, this.height);
  final int width;
  final int height;
}

const _nativeDesktopResolutions = <_DesktopResolution>[
  _DesktopResolution(0, 0),
  _DesktopResolution(2560, 1440),
  _DesktopResolution(1920, 1080),
  _DesktopResolution(1440, 0),
  _DesktopResolution(1280, 720),
  _DesktopResolution(960, 540),
  _DesktopResolution(640, 360),
];
const _nativeDesktopFpsOptions = <int>[5, 8, 10, 15, 20, 30, 60, 90, 144];

String _resolutionLabel(_DesktopResolution resolution, bool en) {
  if (resolution.width == 0) return en ? 'Display native' : '显示器原始分辨率';
  if (resolution.height == 0) {
    return en
        ? '${resolution.width} wide (auto height)'
        : '${resolution.width} 宽（高度自适应）';
  }
  return '${resolution.width} × ${resolution.height}';
}

class _DesktopDialog extends StatefulWidget {
  const _DesktopDialog(
    this.session, {
    super.key,
    this.direct,
    this.showToolbar = false,
    this.closeWindow,
    this.viewportKey,
  });
  final GlobalKey<_DesktopViewportState>? viewportKey;
  final VoidCallback? closeWindow;
  final DesktopProtocol? direct;
  final bool showToolbar;
  final RemoteDesktopSession session;
  @override
  State<_DesktopDialog> createState() => _DesktopDialogState();
}

class _DesktopDialogState extends State<_DesktopDialog> {
  late DesktopProtocol type = widget.direct ?? widget.session.protocol;
  late bool _autoConnecting = widget.direct != null;
  late final port = TextEditingController(
    text: widget.session.remote.toString(),
  );
  final username = TextEditingController();
  final password = TextEditingController();
  Widget? viewer;
  String? message;
  NativeDesktopSettings _settings = const NativeDesktopSettings();

  String get _settingsKey => widget.session._settingsKey(type);

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    await _loadSettings();
    if (!mounted ||
        widget.direct == null ||
        !widget.session.secure ||
        widget.session._closed) {
      return;
    }
    if (widget.session._busy || widget.session.connected) {
      setState(() {
        _autoConnecting = false;
        message = _english(context) ? 'Desktop already active' : '已有远程桌面连接';
      });
      return;
    }
    await connect(_english(context));
    if (mounted) setState(() => _autoConnecting = false);
  }

  @override
  void dispose() {
    if (viewer != null) unawaited(widget.session.stop());
    username.dispose();
    password.dispose();
    port.dispose();
    super.dispose();
  }

  Future<void> _loadSettings() async {
    if (!type.native) return;
    final key = _settingsKey;
    final prefs = await SharedPreferences.getInstance();
    if (!mounted || _settingsKey != key) return;
    final saved = NativeDesktopSettings.decode(prefs.getString(key));
    if (saved == null) return;
    final knownResolution = _nativeDesktopResolutions.any(
      (resolution) =>
          resolution.width == saved.width && resolution.height == saved.height,
    );
    if (!knownResolution || !_nativeDesktopFpsOptions.contains(saved.fps)) {
      return;
    }
    setState(() => _settings = saved);
  }

  Future<void> _saveSettings() async {
    final key = _settingsKey;
    final value = _settings.encode();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(key, value);
  }

  Future<void> connect(bool en) async {
    final session = widget.session;
    if (session._busy || session.connected) return;
    final number = type.native ? 0 : int.tryParse(port.text.trim()) ?? 0;
    if (!type.native && (number < 1 || number > 65535)) {
      setState(
        () => message = en ? 'Enter a port from 1 to 65535.' : '端口范围为 1–65535。',
      );
      return;
    }
    if (type == DesktopProtocol.rdp && username.text.trim().isEmpty) {
      setState(
        () => message = en ? 'Enter your RDP username.' : '请输入 RDP 用户名。',
      );
      return;
    }
    setState(() => message = null);
    try {
      final user = username.text.trim();
      await session.start(type, number, settings: _settings);
      try {
        if (!mounted || !session.connected) return;
        final secret = type.native ? '' : password.text;
        password.clear();
        if (widget.closeWindow != null) {
          setState(
            () => viewer = _DesktopViewer(
              session,
              user,
              secret,
              en,
              onDisconnect: widget.closeWindow,
              showToolbar: widget.showToolbar,
              viewportKey: widget.viewportKey,
            ),
          );
          return;
        }
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _DesktopViewer(session, user, secret, en),
        );
        if (mounted && type.native) {
          setState(() => _settings = session._settings);
        }
      } finally {
        if (viewer == null) await session.stop();
      }
    } catch (e) {
      if (mounted) setState(() => message = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final en = _english(context);
    final s = widget.session;
    if (viewer != null) return viewer!;
    if (_autoConnecting && s.secure && !s._closed && message == null) {
      final name = type == DesktopProtocol.mac ? 'Mac' : type.label;
      return Center(child: Text(en ? 'Connecting to $name…' : '正在连接 $name…'));
    }
    final content = ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        if (!s.secure || s._closed) {
          return Text(en ? 'Connect via HTTPS first.' : '请先通过 HTTPS 连接服务器。');
        }
        final busy = s._busy || s.connected;
        final protocols = s._windowsHost
            ? const [DesktopProtocol.windows, DesktopProtocol.rdp]
            : DesktopProtocol.values;
        final selectedResolution = _nativeDesktopResolutions.indexWhere(
          (resolution) =>
              resolution.width == _settings.width &&
              resolution.height == _settings.height,
        );
        final resolutionIndex = selectedResolution < 0 ? 3 : selectedResolution;
        final fpsValue = _nativeDesktopFpsOptions.contains(_settings.fps)
            ? _settings.fps
            : 8;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              type == DesktopProtocol.windows
                  ? (en
                        ? 'Control the primary display of the signed-in Windows user. Keep the desktop unlocked and Xingxun running in that session. No RDP service is required.'
                        : '控制 Windows 当前用户的主显示器。请在已登录的桌面中运行星巡服务端并保持解锁，无需开启 RDP。')
                  : type == DesktopProtocol.linux
                  ? (en
                        ? 'Run Xingxun in the signed-in Linux X11 session. Uses H.264 when available. Wayland is not supported.'
                        : '请在已登录的 Linux X11 桌面中运行星巡服务端。优先使用 H.264，无需开启 VNC 或 RDP。暂不支持 Wayland。')
                  : type == DesktopProtocol.mac
                  ? (en
                        ? 'Uses native macOS screen capture and input on the server. Screen Sharing, VNC and RDP are not required.'
                        : '由 macOS 服务端直接采集屏幕并注入键鼠事件，无需开启「屏幕共享」、VNC 或 RDP。')
                  : (en
                        ? 'Enable the selected service on the server. Passwords are not saved.'
                        : '请先在服务器启用对应的桌面服务。密码仅用于本次连接。'),
            ),
            if (type == DesktopProtocol.mac)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  en
                      ? 'On the Mac, allow Screen Recording and Accessibility for the program running Xingxun (System Settings → Privacy & Security), then reconnect. Requires a macOS server (14 or later).'
                      : '请在 Mac 的「系统设置 → 隐私与安全性」中为运行星巡服务的程序授予屏幕录制和辅助功能权限，然后重新连接。需要 macOS 14 及以上的服务端。',
                ),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                for (final p in protocols)
                  ChoiceChip(
                    label: Text(p.label),
                    selected: type == p,
                    onSelected: busy
                        ? null
                        : (selected) {
                            if (selected && p != type) {
                              setState(() {
                                type = p;
                                _settings = const NativeDesktopSettings();
                                password.clear();
                                message = null;
                                port.text = p.native ? '' : p.port.toString();
                              });
                              unawaited(_loadSettings());
                            }
                          },
                  ),
              ],
            ),
            if (type.native) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: InputDecorator(
                      decoration: InputDecoration(
                        labelText: en ? 'Resolution' : '分辨率',
                        contentPadding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                        helperText: en
                            ? 'Fit to the display aspect ratio'
                            : '按显示器比例缩放到所选范围内',
                        helperMaxLines: 2,
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: resolutionIndex,
                          isExpanded: true,
                          isDense: true,
                          items: [
                            for (
                              var i = 0;
                              i < _nativeDesktopResolutions.length;
                              i++
                            )
                              DropdownMenuItem<int>(
                                value: i,
                                child: Text(
                                  _resolutionLabel(
                                    _nativeDesktopResolutions[i],
                                    en,
                                  ),
                                ),
                              ),
                          ],
                          onChanged: busy
                              ? null
                              : (value) {
                                  if (value == null) return;
                                  final preset =
                                      _nativeDesktopResolutions[value];
                                  setState(
                                    () => _settings = NativeDesktopSettings(
                                      width: preset.width,
                                      height: preset.height,
                                      fps: _settings.fps,
                                    ),
                                  );
                                  unawaited(_saveSettings());
                                },
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: InputDecorator(
                      decoration: InputDecoration(
                        labelText: en ? 'Refresh rate' : '刷新率',
                        contentPadding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<int>(
                          value: fpsValue,
                          isExpanded: true,
                          isDense: true,
                          items: [
                            for (final value in _nativeDesktopFpsOptions)
                              DropdownMenuItem<int>(
                                value: value,
                                child: Text('$value FPS'),
                              ),
                          ],
                          onChanged: busy
                              ? null
                              : (value) {
                                  if (value == null) return;
                                  setState(
                                    () => _settings = NativeDesktopSettings(
                                      width: _settings.width,
                                      height: _settings.height,
                                      fps: value,
                                    ),
                                  );
                                  unawaited(_saveSettings());
                                },
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (!type.native)
              TextField(
                controller: port,
                enabled: !busy && !s._windowsHost,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: en ? 'Server port' : '服务器端口',
                ),
              ),
            if (type == DesktopProtocol.rdp)
              TextField(
                controller: username,
                enabled: !busy,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: en ? 'Username or domain\\user' : '用户名或 域名\\用户名',
                ),
              ),
            if (!type.native)
              TextField(
                controller: password,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                enabled: !busy,
                onSubmitted: (_) => connect(en),
                decoration: InputDecoration(
                  labelText: type == DesktopProtocol.vnc
                      ? (en ? 'VNC password' : 'VNC 专用密码')
                      : (en ? 'RDP password' : 'RDP 登录密码'),
                  helperMaxLines: 3,
                  helperText: type == DesktopProtocol.vnc
                      ? (en
                            ? 'On Mac, use the VNC password set in Sharing. Leave blank only if authentication is disabled.'
                            : '连接 Mac 时请填写「共享」中设置的 VNC 专用密码。Mac 登录密码和星巡密钥不能代替它。仅无认证时留空。')
                      : null,
                ),
              ),
            if (message != null) Text(message!),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: busy ? null : () => connect(en),
              child: Text(en ? 'Connect' : '连接'),
            ),
          ],
        );
      },
    );
    if (widget.closeWindow != null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: SizedBox(width: 440, child: content),
        ),
      );
    }
    return MacDialog(
      title: Text(en ? 'Remote desktop via HTTPS' : 'HTTPS 远程桌面'),
      content: content,
    );
  }
}
