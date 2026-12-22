part of 'main.dart';

class _DesktopViewer extends StatefulWidget {
  const _DesktopViewer(
    this.session,
    this.username,
    this.password,
    this.en, {
    this.onDisconnect,
    this.showToolbar = false,
    this.viewportKey,
  });
  final GlobalKey<_DesktopViewportState>? viewportKey;
  final VoidCallback? onDisconnect;
  final bool showToolbar;
  final RemoteDesktopSession session;
  final String username;
  final String password;
  final bool en;
  @override
  State<_DesktopViewer> createState() => _DesktopViewerState();
}

class _DesktopViewerState extends State<_DesktopViewer>
    with WidgetsBindingObserver {
  DesktopTransport? client;
  bool get rdp => widget.session.protocol == DesktopProtocol.rdp;
  bool get isNative => widget.session.protocol.native;
  bool get linux => widget.session.protocol == DesktopProtocol.linux;
  bool get windows => widget.session.protocol == DesktopProtocol.windows;
  String get protocol => widget.session.protocol.label;
  String? notice;
  String transferStatus = '';
  Timer? statusTimer;
  void showTransferStatus(String message) {
    if (!mounted) return;
    statusTimer?.cancel();
    setState(() => transferStatus = message);
    statusTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => transferStatus = '');
    });
  }

  static final scanCodes = {
    for (final entry in kWindowsToPhysicalKey.entries) entry.value: entry.key,
  };
  static final x11Keycodes = {
    for (final entry in kLinuxToPhysicalKey.entries)
      if (entry.key >= 8 && entry.key <= 255) entry.value: entry.key,
  };
  ui.Image? image;
  _DesktopStream? stream;
  String? failure;
  final focus = FocusNode();
  final pressed = <int, int>{};
  // Hold Command until the chord is known. Sending Super before a local
  // paste can open the Linux application launcher on key release.
  final deferredCommand = <int, int>{};

  void flushCommand() {
    for (final entry in deferredCommand.entries) {
      pressed[entry.key] = entry.value;
      client?.key(entry.value, true);
    }
    deferredCommand.clear();
  }

  int lastX = 0, lastY = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isNative) {
      widget.session.addListener(_syncNative);
      _syncNative();
    } else {
      unawaited(open());
    }
  }

  void _refreshStream() {
    if (mounted) setState(() {});
  }

  void _syncNative() {
    if (!mounted) return;
    final next = widget.session._stream;
    if (stream == next) {
      _refreshStream();
      return;
    }
    if (client != null) release();
    stream?.onChanged = null;
    setState(() {
      stream = next;
      client = next?.client;
      if (next == null) return;
      final native = next.client;
      next.onChanged = _refreshStream;
      transferStatus = '';
      native._clipStatus = showTransferStatus;
      notice = native.accessibility || windows
          ? null
          : linux
          ? (widget.en
                ? 'View only. Enable the XTEST extension on the Linux X server to control the keyboard and mouse.'
                : '当前只能查看画面。请在 Linux 的 X 服务器启用 XTEST 扩展后重新连接，以使用键鼠。')
          : widget.en
          ? 'Allow Accessibility in System Settings → Privacy & Security on the Mac to control the keyboard and mouse, then reconnect.'
          : 'Mac 服务端尚未获得辅助功能权限：可以查看画面，但键鼠操作会被系统忽略。请在「系统设置 → 隐私与安全性 → 辅助功能」中授权后重新连接。';
    });
  }

  Future<void> open() async {
    try {
      final proxy = widget.session._proxy!;
      if (rdp) {
        final desktop = RdpClient(
          proxy.port,
          widget.session.api._origin.host,
          widget.username,
          widget.password,
        );
        client = desktop;
        await desktop.run(render, verify);
        return;
      }
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        proxy.port,
        timeout: const Duration(seconds: 5),
      );
      if (!mounted || widget.session._proxy != proxy) {
        socket.destroy();
        return;
      }
      socket.setOption(SocketOption.tcpNoDelay, true);
      final vnc = VncClient(socket);
      client = vnc;
      await vnc
          .initialize(widget.password)
          .timeout(const Duration(seconds: 30));
      await vnc.run(() => render(vnc.pixels, vnc.width, vnc.height));
    } catch (e) {
      if (mounted) {
        setState(() => failure = widget.session.error ?? e.toString());
      }
    } finally {
      client?.close();
    }
  }

  Future<bool> verify(String hash) async {
    if (!mounted) return false;
    final en = widget.en;
    return await showMacDialog<bool>(
          context: context,
          builder: (ctx) => MacDialog(
            title: Text(en ? 'Untrusted RDP certificate' : 'RDP 证书不受信任'),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  en
                      ? 'Check this SHA-256 fingerprint with your administrator before continuing.'
                      : '请向管理员核对服务器的 SHA-256 证书指纹，确认一致后再继续。',
                ),
                const SizedBox(height: 12),
                SelectableText(hash),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(en ? 'Cancel' : '取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(en ? 'Trust once' : '仅本次信任'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> render(Uint8List pixels, int width, int height) async {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      pixels,
      width,
      height,
      rdp ? ui.PixelFormat.bgra8888 : ui.PixelFormat.rgba8888,
      done.complete,
    );
    final frame = await done.future;
    if (!mounted) {
      frame.dispose();
      return;
    }
    image?.dispose();
    setState(() => image = frame);
  }

  void release() {
    deferredCommand.clear();
    for (final sym in pressed.values) {
      client?.key(sym, false);
    }
    pressed.clear();
    client?.pointer(0, lastX, lastY);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && client != null) release();
  }

  @override
  void dispose() {
    statusTimer?.cancel();
    widget.session.removeListener(_syncNative);
    WidgetsBinding.instance.removeObserver(this);
    stream?.onChanged = null;
    if (stream == null) client?.close();
    focus.dispose();
    image?.dispose();
    super.dispose();
  }

  static final special = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.backspace: 0xff08,
    LogicalKeyboardKey.tab: 0xff09,
    LogicalKeyboardKey.enter: 0xff0d,
    LogicalKeyboardKey.numpadEnter: 0xff8d,
    LogicalKeyboardKey.escape: 0xff1b,
    LogicalKeyboardKey.delete: 0xffff,
    LogicalKeyboardKey.insert: 0xff63,
    LogicalKeyboardKey.home: 0xff50,
    LogicalKeyboardKey.end: 0xff57,
    LogicalKeyboardKey.arrowLeft: 0xff51,
    LogicalKeyboardKey.arrowUp: 0xff52,
    LogicalKeyboardKey.arrowRight: 0xff53,
    LogicalKeyboardKey.arrowDown: 0xff54,
    LogicalKeyboardKey.pageUp: 0xff55,
    LogicalKeyboardKey.pageDown: 0xff56,
    LogicalKeyboardKey.shiftLeft: 0xffe1,
    LogicalKeyboardKey.shiftRight: 0xffe2,
    LogicalKeyboardKey.controlLeft: 0xffe3,
    LogicalKeyboardKey.controlRight: 0xffe4,
    LogicalKeyboardKey.altLeft: 0xffe9,
    LogicalKeyboardKey.altRight: 0xffea,
    LogicalKeyboardKey.metaLeft: 0xffeb,
    LogicalKeyboardKey.metaRight: 0xffec,
    LogicalKeyboardKey.capsLock: 0xffe5,
    for (int i = 0; i < 12; i++)
      LogicalKeyboardKey(LogicalKeyboardKey.f1.keyId + i): 0xffbe + i,
  };

  KeyEventResult key(FocusNode _, KeyEvent e) {
    final id = e.physicalKey.usbHidUsage;
    final native = widget.session.native;
    final keys = HardwareKeyboard.instance;
    if (native != null && native.textPaste) {
      final mac = defaultTargetPlatform == TargetPlatform.macOS;
      final shortcut = mac
          ? keys.isMetaPressed && !keys.isControlPressed
          : keys.isControlPressed && !keys.isMetaPressed;
      if (shortcut &&
          !keys.isAltPressed &&
          e.logicalKey == LogicalKeyboardKey.keyV &&
          e is! KeyUpEvent) {
        deferredCommand.clear();
        if (e is KeyDownEvent) {
          unawaited(
            native.pasteText(
              shift: keys.isShiftPressed,
              stillFocused: () => mounted && focus.hasFocus && client == native,
            ),
          );
        }
        return KeyEventResult.handled;
      }
      if (mac &&
          e is KeyDownEvent &&
          (e.logicalKey == LogicalKeyboardKey.metaLeft ||
              e.logicalKey == LogicalKeyboardKey.metaRight)) {
        final code = x11Keycodes[e.physicalKey];
        if (code != null) {
          deferredCommand[id] = code;
          return KeyEventResult.handled;
        }
      }
      flushCommand();
    }
    if (native != null &&
        native.fileClipboard &&
        !keys.isShiftPressed &&
        !keys.isAltPressed &&
        (Platform.isMacOS
            ? keys.isMetaPressed && !keys.isControlPressed
            : keys.isControlPressed && !keys.isMetaPressed) &&
        (e.logicalKey == LogicalKeyboardKey.keyC ||
            e.logicalKey == LogicalKeyboardKey.keyV)) {
      if (e is KeyDownEvent) {
        unawaited(
          native.transferFiles(
            upload: e.logicalKey == LogicalKeyboardKey.keyV,
            shortcut: true,
          ),
        );
      }
      return KeyEventResult.handled;
    }
    if (e is KeyUpEvent) {
      final sym = pressed.remove(id);
      if (sym != null) client?.key(sym, false);
    } else {
      final code = e.character?.runes.firstOrNull;
      final value = code != null && code >= 32 ? code : e.logicalKey.keyId;
      final sym = rdp || windows
          ? scanCodes[e.physicalKey]
          : linux
          ? x11Keycodes[e.physicalKey]
          : isNative
          ? (((id >> 16) == 0x07) ? id & 0xffff : null)
          : special[e.logicalKey] ??
                (value >= 32 && value <= 0x10ffff
                    ? (value <= 255 ? value : 0x01000000 | value)
                    : null);
      if (sym != null) {
        client?.key(pressed.putIfAbsent(id, () => sym), true);
      }
    }
    return KeyEventResult.handled;
  }

  Widget screen(ui.Image frame) => screenWith(
    RawImage(
      image: frame,
      width: frame.width.toDouble(),
      height: frame.height.toDouble(),
    ),
    frame.width,
    frame.height,
  );

  Widget screenTexture(int id, int width, int height) =>
      screenWith(Texture(key: ValueKey(id), textureId: id), width, height);

  Widget screenWith(Widget child, int width, int height) {
    void send(Offset position, int buttons, [int scroll = 0]) {
      lastX = position.dx.floor().clamp(0, width - 1);
      lastY = position.dy.floor().clamp(0, height - 1);
      final mask = (buttons & 1) | ((buttons & 2) << 1) | ((buttons & 4) >> 1);
      client?.pointer(mask | scroll, lastX, lastY);
      if (scroll != 0) client?.pointer(mask, lastX, lastY);
    }

    return Focus(
      autofocus: true,
      focusNode: focus,
      onKeyEvent: key,
      onFocusChange: (active) {
        if (!active) release();
      },
      child: RemoteDesktopSurface(
        localCursor: widget.session.native?.localCursor == true,
        onScroll: (position, delta, buttons) {
          final c = client;
          if (c is NativeDesktopClient) {
            c.scroll(
              delta.dx,
              delta.dy,
              position.dx.floor().clamp(0, width - 1),
              position.dy.floor().clamp(0, height - 1),
            );
          } else if (delta.dy != 0) {
            send(position, buttons, delta.dy < 0 ? 8 : 16);
          }
        },
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            focus.requestFocus();
            flushCommand();
            send(e.localPosition, e.buttons);
          },
          onPointerUp: (e) => send(e.localPosition, e.buttons),
          onPointerCancel: (_) => release(),
          onPointerMove: (e) => send(e.localPosition, e.buttons),
          onPointerHover: (e) => send(e.localPosition, e.buttons),
          child: SizedBox(
            width: width.toDouble(),
            height: height.toDouble(),
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final en = widget.en;
    final frame = stream?.image ?? image;
    final native = stream?.client;
    final textureId = native?.textureId;
    final viewWidth = textureId != null ? native!.width : frame?.width;
    final viewHeight = textureId != null ? native!.height : frame?.height;
    final failure = stream?.failure?.toString() ?? this.failure;
    final warming = widget.session._pending?.client.textureId;
    final reconnecting = isNative && widget.session._reconnecting;
    final offline = native?._closed == true;
    final status = reconnecting
        ? (en ? 'Reconnecting…' : '正在重新连接…')
        : transferStatus;
    return DesktopViewport(
      key: widget.viewportKey,
      toolbar: (full, toggle) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (full || widget.showToolbar || widget.onDisconnect == null)
            ColoredBox(
              color: const Color(0xff20242a),
              child: Row(
                children: [
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      '$protocol   ·   ${widget.session.api.profile.name}   ${viewWidth == null ? "" : "$viewWidth × $viewHeight"}',
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                  if (widget.session.traffic case final traffic?)
                    DesktopNetworkSpeed(
                      traffic,
                      compact: MediaQuery.sizeOf(context).width < 640,
                      onDark: true,
                    ),
                  if (viewWidth != null && failure == null && !isNative)
                    TextButton(
                      onPressed: () {
                        release();
                        final chord = rdp
                            ? [0x1d, 0x38, 0xe053]
                            : [0xffe3, 0xffe9, 0xffff];
                        for (final sym in chord) {
                          client?.key(sym, true);
                        }
                        for (final sym in chord.reversed) {
                          client?.key(sym, false);
                        }
                        focus.requestFocus();
                      },
                      child: const Text(
                        'Ctrl + Alt + Del',
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                  _desktopControls(
                    widget.session,
                    full: full,
                    toggle: toggle,
                    exit: widget.onDisconnect ?? () => Navigator.pop(context),
                    onDark: true,
                  ),
                  TextButton.icon(
                    onPressed:
                        widget.onDisconnect ?? () => Navigator.pop(context),
                    icon: const Icon(Icons.close, color: Colors.white),
                    label: Text(
                      en ? 'Disconnect' : '断开',
                      style: const TextStyle(color: Colors.white),
                    ),
                  ),
                ],
              ),
            ),
          if (notice != null)
            ColoredBox(
              color: const Color(0xff5c4314),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.warning_amber_rounded,
                      color: Colors.white,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        notice!,
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Keep the new texture in the paint pass while the previous
          // desktop still covers it. Offstage textures never report frames.
          if (warming != null)
            Positioned.fill(
              child: IgnorePointer(child: Texture(textureId: warming)),
            ),
          ColoredBox(
            color: Colors.black,
            child: offline || failure != null || viewWidth == null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (offline && reconnecting)
                          const CircularProgressIndicator(color: Colors.white)
                        else
                          Text(
                            failure ??
                                (en
                                    ? 'Connecting to $protocol…'
                                    : '正在连接 $protocol…'),
                            style: const TextStyle(color: Colors.white),
                          ),
                        if (offline && !reconnecting)
                          TextButton.icon(
                            onPressed: widget.session._retryNow,
                            icon: const Icon(Icons.refresh),
                            label: Text(en ? 'Reconnect' : '重新连接'),
                          ),
                      ],
                    ),
                  )
                : textureId != null
                ? screenTexture(textureId, viewWidth, viewHeight!)
                : screen(frame!),
          ),
          if (status.isNotEmpty)
            Positioned(
              bottom: 16,
              left: 16,
              right: 16,
              child: IgnorePointer(
                child: Center(
                  child: Material(
                    color: Colors.black87,
                    borderRadius: BorderRadius.circular(10),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 9,
                      ),
                      child: Text(
                        status,
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Keep the cursor region inside the fitted frame so letterboxing, window
/// controls and the full-screen toolbar retain their normal system cursors.
class RemoteDesktopSurface extends StatelessWidget {
  const RemoteDesktopSurface({
    super.key,
    required this.child,
    this.onScroll,
    this.localCursor = false,
  });
  final bool localCursor;
  final void Function(Offset position, Offset delta, int buttons)? onScroll;
  final Widget child;

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.contain,
    child: MouseRegion(
      cursor: localCursor ? SystemMouseCursors.basic : SystemMouseCursors.none,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerSignal: (event) {
          if (event is! PointerScrollEvent ||
              onScroll == null ||
              event.scrollDelta == Offset.zero) {
            return;
          }
          WidgetsBinding.instance.pointerSignalResolver.register(event, (_) {
            onScroll!(event.localPosition, event.scrollDelta, event.buttons);
          });
        },
        // macOS reports precision scrolling as a content pan, opposite to
        // wheel deltas. Only positions need the fitted image transform.
        onPointerPanZoomUpdate: (event) {
          if (event.panDelta != Offset.zero) {
            onScroll?.call(event.localPosition, -event.panDelta, event.buttons);
          }
        },
        child: child,
      ),
    ),
  );
}

class DesktopViewport extends StatefulWidget {
  const DesktopViewport({
    super.key,
    required this.toolbar,
    required this.child,
  });
  final Widget Function(bool, VoidCallback) toolbar;
  final Widget child;
  @override
  State<DesktopViewport> createState() => _DesktopViewportState();
}

class _DesktopViewportState extends State<DesktopViewport> {
  static const channel = OptionalMethodChannel('xingxun/desktopFullscreen');
  final portal = OverlayPortalController();
  bool full = false;
  bool visible = false;

  void toggle() {
    setState(() {
      full = !full;
      visible = false;
    });
    if (full) {
      portal.show();
    } else {
      portal.hide();
    }
    unawaited(channel.invokeMethod<void>('set', full));
  }

  @override
  void dispose() {
    if (full) unawaited(channel.invokeMethod<void>('set', false));
    super.dispose();
  }

  void reveal(bool value) {
    if (visible != value) setState(() => visible = value);
  }

  @override
  Widget build(BuildContext context) {
    return OverlayPortal(
      controller: portal,
      overlayLocation: OverlayChildLocation.rootOverlay,
      overlayChildBuilder: (_) => Positioned.fill(child: viewport()),
      child: full ? const SizedBox.expand() : viewport(),
    );
  }

  Widget viewport() {
    final bar = widget.toolbar(full, toggle);
    return Material(
      color: Colors.black,
      child: MouseRegion(
        onHover: full && !visible
            ? (event) => reveal(event.localPosition.dy <= 12)
            : null,
        onExit: (_) => reveal(false),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Column(
              children: [
                if (!full) bar,
                Expanded(child: widget.child),
              ],
            ),
            if (full && visible)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: MouseRegion(onExit: (_) => reveal(false), child: bar),
              ),
          ],
        ),
      ),
    );
  }
}
