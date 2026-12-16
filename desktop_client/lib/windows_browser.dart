import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview_platform_interface/flutter_inappwebview_platform_interface.dart'
    as web;
import 'package:flutter_inappwebview_windows/flutter_inappwebview_windows.dart'
    as win;

/// WebView2 shares proxy settings and cookies within one environment. Each
/// browser window has its own environment, even on the same remote server.
class WindowsBrowser {
  WindowsBrowser._(
    this._environment,
    this._folder,
    this._port,
    this._realm,
    this._password,
    this._receive,
  );

  final win.WindowsWebViewEnvironment _environment;
  final Directory _folder;
  final int _port;
  final String _realm;
  final String _password;
  final Future<dynamic> Function(MethodCall) _receive;
  final _pages = <int, _Page>{};
  bool _closed = false;

  static Future<WindowsBrowser> open({
    required int port,
    required String realm,
    required String password,
    required Future<dynamic> Function(MethodCall) receive,
  }) async {
    final factory = win.WindowsWebViewEnvironment.static();
    final version = await factory.getAvailableVersion();
    if (version == null || version.isEmpty) {
      throw const WebViewRuntimeMissing();
    }
    final folder = await Directory.systemTemp.createTemp('xingxun-webview2-');
    try {
      final environment = await factory.create(
        settings: web.WebViewEnvironmentSettings(
          userDataFolder: folder.path,
          // Disable Chromium's implicit localhost bypass. The server is the
          // destination of localhost requests, including HTTPS and subresources.
          additionalBrowserArguments:
              '--proxy-server=http://127.0.0.1:$port '
              '--proxy-bypass-list=<-loopback> --disable-quic '
              '--force-webrtc-ip-handling-policy=disable_non_proxied_udp',
        ),
      );
      return WindowsBrowser._(
        environment,
        folder,
        port,
        realm,
        password,
        receive,
      );
    } catch (_) {
      unawaited(_deleteProfile(folder));
      rethrow;
    }
  }

  // Never supply the local proxy credentials to an origin's HTTP 401 challenge.
  web.HttpAuthResponse? authenticate(web.URLProtectionSpace space) {
    if (_closed ||
        space.host != '127.0.0.1' ||
        space.port != _port ||
        space.protocol != 'http' ||
        space.realm != _realm) {
      return null;
    }
    return web.HttpAuthResponse(
      action: web.HttpAuthResponseAction.PROCEED,
      username: 'browser',
      password: _password,
    );
  }

  Future<void> send(String method, int id, {String? url}) async {
    if (_closed) return;
    switch (method) {
      case 'home':
      case 'closeTab':
        _pages.remove(id)?.dispose();
      case 'load':
        final page = _pages.putIfAbsent(id, () => _Page(this, id));
        await page.command(method, url: url);
      case 'selectTab':
      case 'hideTabs':
        // The Flutter tab strip owns visibility and focus.
        return;
      default:
        await _pages[id]?.command(method);
    }
  }

  Future<bool> _popup(int source, web.CreateWindowAction request) async {
    if (_closed || !_pages.containsKey(source)) return false;
    // WebView2 hands over the original request when the new view is bound
    // to windowId. Loading the URL ourselves would discard POST and opener.
    final id = -request.windowId - 1;
    if (_pages.containsKey(id)) return false;
    _pages[id] = _Page(this, id, windowId: request.windowId);
    await _receive(
      MethodCall('newTab', {
        'tabId': id,
        'sourceId': source,
        'url': request.request.url?.toString() ?? '',
      }),
    );
    return _pages.containsKey(id);
  }

  Widget viewport(BuildContext context, int active) => Stack(
    fit: StackFit.expand,
    children: [
      for (final page in _pages.values)
        Offstage(
          key: ObjectKey(page),
          offstage: page.id != active,
          child: ExcludeFocus(
            excluding: page.id != active,
            child: page.build(context),
          ),
        ),
    ],
  );

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final page in _pages.values) {
      page.dispose();
    }
    _pages.clear();
    try {
      await _environment.dispose();
    } on PlatformException {
      // The native window may already have closed.
    } finally {
      await _deleteProfile(_folder);
    }
  }

  static Future<void> _deleteProfile(Directory directory) async {
    // WebView2 releases profile locks asynchronously when its last tab exits.
    for (final ms in [0, 250, 1000, 3000, 8000]) {
      if (ms != 0) await Future<void>.delayed(Duration(milliseconds: ms));
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
        return;
      } on FileSystemException {
        continue;
      }
    }
  }
}

class WebViewRuntimeMissing implements Exception {
  const WebViewRuntimeMissing();
}

class _Page {
  _Page(this.browser, this.id, {this.windowId});

  final WindowsBrowser browser;
  final int id;
  final int? windowId;
  web.PlatformInAppWebViewController? _controller;
  String? _pending;
  String _url = '', _title = '';
  bool _loading = false, _back = false, _forward = false, _disposed = false;
  int _historyRequest = 0;
  Timer? _selectionTimer;

  late final win.WindowsInAppWebViewWidget
  _view = win.WindowsInAppWebViewWidget(
    win.WindowsInAppWebViewWidgetCreationParams(
      webViewEnvironment: browser._environment,
      windowId: windowId,
      initialSettings: web.InAppWebViewSettings(
        incognito: true,
        generalAutofillEnabled: false,
        passwordAutosaveEnabled: false,
        javaScriptBridgeEnabled: false,
        statusBarEnabled: false,
        supportMultipleWindows: true,
      ),
      initialUserScripts: UnmodifiableListView([
        web.UserScript(
          injectionTime: web.UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
          source: '''
            for (const name of ['RTCPeerConnection','webkitRTCPeerConnection',
                 'RTCIceTransport','RTCDataChannel','WebTransport']) {
              try { Object.defineProperty(window, name,
                {value: undefined, configurable: false}); } catch (_) {}
            }
          ''',
        ),
      ]),
      onWebViewCreated: (controller) {
        if (_disposed) {
          _view.dispose();
          return;
        }
        _controller = controller;
        final pending = _pending;
        _pending = null;
        if (pending != null) {
          unawaited(
            command('load', url: pending).catchError((Object e) {
              _finish(error: e.toString());
            }),
          );
        }
      },
      onReceivedHttpAuthRequest: (_, challenge) =>
          browser.authenticate(challenge.protectionSpace),
      onLaunchingExternalUriScheme: (_, _) =>
          web.LaunchingExternalUriSchemeResponse(cancel: true),
      onCreateWindow: (_, request) => browser._popup(id, request),
      onCloseWindow: (_) {
        if (!_disposed) {
          unawaited(browser._receive(MethodCall('closeTab', {'tabId': id})));
        }
      },
      onLoadStart: (_, url) {
        _historyRequest++;
        _loading = true;
        _title = '';
        _location(url);
        _selection(false);
        _emit();
      },
      onTitleChanged: (_, title) {
        _title = title ?? '';
        _emit();
      },
      onUpdateVisitedHistory: (_, url, _) {
        _location(url);
        unawaited(_refreshHistory());
      },
      onLoadStop: (_, url) {
        _location(url);
        _finish();
      },
      onReceivedError: (_, request, error) {
        if (request.isForMainFrame != false) _finish(error: error.description);
      },
      onReceivedHttpError: (_, request, response) {
        if (request.isForMainFrame != false) {
          _finish(error: 'HTTP ${response.statusCode}');
        }
      },
      onProgressChanged: (_, progress) {
        // WebView2 reports 100 before either success or failure. Some TLS
        // failures only send progress. Wait for success to read history.
        if (progress == 100 && _loading) {
          _loading = false;
          _emit();
        }
      },
    ),
  );

  void _location(web.WebUri? uri) {
    if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
      _url = uri.toString();
    }
  }

  void _finish({String? error}) {
    if (error != null) _historyRequest++;
    _loading = false;
    _emit(error: error);
    if (error == null) unawaited(_refreshHistory());
  }

  void _emit({String? error}) {
    if (_disposed) return;
    unawaited(
      browser._receive(
        MethodCall('event', {
          'tabId': id,
          'title': _title,
          'url': _url,
          'loading': _loading,
          'back': _back,
          'forward': _forward,
          'error': ?error,
        }),
      ),
    );
  }

  Future<void> _refreshHistory() async {
    final controller = _controller;
    if (controller == null || _disposed) return;
    final request = ++_historyRequest;
    try {
      final flags = await Future.wait([
        controller.canGoBack(),
        controller.canGoForward(),
      ]);
      if (_disposed || request != _historyRequest) return;
      _back = flags[0];
      _forward = flags[1];
      _emit();
    } on PlatformException {
      // A closing tab may no longer have a native history.
    }
  }

  Future<void> command(String method, {String? url}) async {
    if (_disposed) return;
    final controller = _controller;
    if (method == 'load') {
      _url = url!;
      if (controller == null) {
        _pending = url;
        return;
      }
      await controller.loadUrl(
        urlRequest: web.URLRequest(url: web.WebUri(url)),
      );
      return;
    }
    if (method == 'stop') {
      _pending = null;
      await controller?.stopLoading();
      _finish();
      return;
    }
    if (controller == null) return;
    switch (method) {
      case 'back':
        await controller.goBack();
      case 'forward':
        await controller.goForward();
      case 'reload':
        await controller.reload();
      case 'copy':
        final text = await _selectedText();
        if (!_disposed && text.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: text));
        }
    }
  }

  Future<String> _selectedText() async {
    final value = await _controller?.evaluateJavascript(
      source: '''
      (() => {
        const e = document.activeElement;
        if (e && typeof e.selectionStart === 'number' && e.type !== 'password')
          return e.value.slice(e.selectionStart, e.selectionEnd);
        return String(window.getSelection() || '');
      })()
    ''',
    );
    return value is String ? value : '';
  }

  void _selection(bool selected) {
    if (!_disposed) {
      unawaited(
        browser._receive(
          MethodCall('event', {
            'tabId': id,
            'type': 'selection',
            'selected': selected,
          }),
        ),
      );
    }
  }

  Widget build(BuildContext context) => Listener(
    onPointerUp: (_) {
      _selectionTimer?.cancel();
      _selectionTimer = Timer(const Duration(milliseconds: 80), () async {
        try {
          _selection((await _selectedText()).isNotEmpty);
        } on PlatformException {
          _selection(false);
        }
      });
    },
    child: _view.build(context),
  );

  void dispose() {
    _disposed = true;
    _selectionTimer?.cancel();
    if (_controller != null) _view.dispose();
    _controller = null;
  }
}
