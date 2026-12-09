import Cocoa
import Quartz
import FlutterMacOS
import ObjectiveC.runtime
import UniformTypeIdentifiers
import WebKit
import Network

/// 文件预览浮层的最大化 / 还原控制：默认 800 × 580，最大化时占满应用窗口内容区。
final class PreviewSizeController: NSObject {
  private weak var panel: NSPanel?
  private weak var host: NSWindow?
  private let normalSize: NSSize
  private var large = false

  init(panel: NSPanel, host: NSWindow, normalSize: NSSize) {
    self.panel = panel
    self.host = host
    self.normalSize = normalSize
    super.init()
  }

  /// 在浮层底部按钮行右侧放置按钮，面板变宽时保持在右侧。
  func attach(to content: NSView) {
    let inset: CGFloat = 12
    let width: CGFloat = 84
    let toggle = NSButton(title: "最大化", target: self, action: #selector(toggleSize(_:)))
    toggle.bezelStyle = .rounded
    toggle.frame = NSRect(
      x: content.bounds.width - inset - width,
      y: 8,
      width: width,
      height: 30
    )
    toggle.autoresizingMask = [.minXMargin]
    content.addSubview(toggle)
  }

  @objc private func toggleSize(_ sender: NSButton) {
    guard let panel = panel, let host = host else { return }
    large.toggle()
    // normalSize 是面板内容尺寸（与创建时的 contentRect 一致）；
    // setFrame 使用含标题栏的外框尺寸，所以这里按外框换算：
    // 还原回到初始内框尺寸，最大化占用宿主窗口内容区并留 12/24 点边距。
    let normalFrame = panel.frameRect(
      forContentRect: NSRect(origin: .zero, size: normalSize)
    ).size
    let target: NSSize
    if large {
      let content = host.contentRect(forFrameRect: host.frame).size
      target = NSSize(
        width: max(normalFrame.width, content.width - 24),
        height: max(normalFrame.height, content.height - 24)
      )
    } else {
      target = normalFrame
    }
    var frame = panel.frame
    frame.size = target
    panel.setFrame(frame, display: true, animate: true)
    sender.title = large ? "还原" : "最大化"
  }
}

class MainFlutterWindow: NSWindow {
  private var previewSizeController: PreviewSizeController?

  @objc private func closePreview(_ sender: NSButton) {
    if let sheet = sender.window { endSheet(sheet) }
  }


  override func awakeFromNib() {
    // Flutter's AX bridge can dispatch startEditing to a generic AX node during
    // a semantics role transition. Only real FlutterTextField instances implement
    // editing. Keep generic nodes valid until the next semantics update.
    if let nodeClass = NSClassFromString("AXPlatformNodeCocoa") {
      let selector = NSSelectorFromString("startEditing")
      if class_getInstanceMethod(nodeClass, selector) == nil {
        let ignoreGenericNode: @convention(block) (AnyObject) -> Void = { _ in }
        class_addMethod(nodeClass, selector, imp_implementationWithBlock(ignoreGenericNode), "v@:")
      }
    }
    let flutterViewController = FlutterViewController()
    self.setContentSize(NSSize(width: 1440, height: 900))
    self.minSize = NSSize(width: 1000, height: 700)
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    let cursorChannel = FlutterMethodChannel(name: "xingxun/cursor", binaryMessenger: flutterViewController.engine.binaryMessenger)
    cursorChannel.setMethodCallHandler { call, result in
      guard call.method == "diagonal", let reverse = call.arguments as? Bool else {
        result(FlutterMethodNotImplemented)
        return
      }
      let image = NSImage(size: NSSize(width: 28, height: 28), flipped: false) { _ in
        let path = NSBezierPath()
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
          NSPoint(x: x, y: reverse ? 28 - y : y)
        }
        path.move(to: point(5, 23))
        path.line(to: point(23, 5))
        path.move(to: point(5, 16))
        path.line(to: point(5, 23))
        path.line(to: point(12, 23))
        path.move(to: point(16, 5))
        path.line(to: point(23, 5))
        path.line(to: point(23, 12))
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        NSColor.white.setStroke()
        path.lineWidth = 5
        path.stroke()
        NSColor.black.setStroke()
        path.lineWidth = 2.5
        path.stroke()
        return true
      }
      NSCursor(image: image, hotSpot: NSPoint(x: 14, y: 14)).set()
      result(nil)
    }

    let previewChannel = FlutterMethodChannel(name: "xingxun/preview", binaryMessenger: flutterViewController.engine.binaryMessenger)
    previewChannel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "open", let path = call.arguments as? String, let parent = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      let normalSize = NSSize(width: 800, height: 580)
      let panel = NSPanel(contentRect: NSRect(origin: .zero, size: normalSize), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
      let url = URL(fileURLWithPath: path)
      panel.title = url.lastPathComponent
      guard let preview = QLPreviewView(frame: NSRect(x: 0, y: 45, width: normalSize.width, height: normalSize.height - 45), style: .normal) else {
        result(FlutterError(code: "preview", message: "无法打开预览", details: nil))
        return
      }
      preview.autoresizingMask = [.width, .height]
      preview.previewItem = url as NSURL
      panel.contentView?.addSubview(preview)
      let close = NSButton(title: "关闭", target: parent, action: #selector(MainFlutterWindow.closePreview(_:)))
      close.frame = NSRect(x: 12, y: 8, width: 80, height: 30)
      close.keyEquivalent = "\u{1b}"
      panel.contentView?.addSubview(close)
      let sizeController = PreviewSizeController(panel: panel, host: parent, normalSize: normalSize)
      parent.previewSizeController = sizeController
      if let content = panel.contentView {
        sizeController.attach(to: content)
      }
      parent.beginSheet(panel) { _ in
        preview.close()
        parent.previewSizeController = nil
        result(nil)
      }
    }
    let browserRegistrar = flutterViewController.registrar(forPlugin: "LocalBrowser")
    browserRegistrar.register(LocalBrowserFactory(messenger: flutterViewController.engine.binaryMessenger), withId: "xingxun/local-browser")
    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}

// Local WebKit rendering with mandatory, per-view authenticated SOCKS forwarding.
final class LocalBrowserFactory: NSObject, FlutterPlatformViewFactory {
  let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? { FlutterStandardMessageCodec.sharedInstance() }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    guard #available(macOS 14.0, *), let args = args as? [String: Any],
      let port = args["port"] as? Int, let password = args["password"] as? String else {
      return NSTextField(labelWithString: "服务器代理浏览器需要 macOS 14 或更新版本")
    }
    return LocalBrowserView(id: viewId, messenger: messenger, port: port, password: password)
  }
}

@available(macOS 14.0, *)
final class LocalBrowserView: NSView, WKNavigationDelegate, WKUIDelegate {
  private let web: WKWebView
  private let channel: FlutterMethodChannel
  private var observations: [NSKeyValueObservation] = []
  private let hoverHandler = BrowserHoverHandler()
  init(id: Int64, messenger: FlutterBinaryMessenger, port: Int, password: String) {
    channel = FlutterMethodChannel(name: "xingxun/browser/\(id)", binaryMessenger: messenger)
    let config = WKWebViewConfiguration()
    let store = WKWebsiteDataStore.nonPersistent()
    var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!))
    proxy.allowFailover = false
    proxy.applyCredential(username: "browser", password: password)
    store.proxyConfigurations = [proxy]
    config.websiteDataStore = store
    // Prevent WebRTC from opening UDP routes outside the TCP proxy.
    let script = "Object.defineProperty(window, 'RTCPeerConnection', {value: undefined, configurable: false}); Object.defineProperty(window, 'webkitRTCPeerConnection', {value: undefined, configurable: false});"
    config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    config.userContentController.add(hoverHandler, name: "browserHover")
    let hoverScript = """
      (() => {
        let previous = '';
        function send(url, cursor) {
          const state = url + '|' + cursor;
          if (state === previous) return;
          previous = state;
          window.webkit.messageHandlers.browserHover.postMessage({url, cursor});
        }
        document.addEventListener('mousemove', event => {
          const target = event.target instanceof Element ? event.target : null;
          const link = target?.closest('a[href]');
          const style = target ? getComputedStyle(target).cursor : 'auto';
          const text = target?.closest('input:not([type=button]):not([type=submit]),textarea,[contenteditable=true]');
          const button = target?.closest('button,[role=button]');
          send(link?.href || '', style === 'text' || text ? 'text' : style === 'pointer' || link || button ? 'click' : 'basic');
        }, {passive:true});
        document.addEventListener('mouseout', event => {if (!event.relatedTarget) send('', 'basic');});
      })();
      """
    config.userContentController.addUserScript(WKUserScript(source: hoverScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    web = WKWebView(frame: .zero, configuration: config)
    super.init(frame: .zero)
    hoverHandler.onHover = { [weak self] url, cursor in
      switch cursor {
      case "click": NSCursor.pointingHand.set()
      case "text": NSCursor.iBeam.set()
      default: NSCursor.arrow.set()
      }
      self?.channel.invokeMethod("event", arguments: ["type":"hover", "url":url, "cursor":cursor])
    }
    web.navigationDelegate = self
    web.uiDelegate = self
    web.autoresizingMask = [.width, .height]
    addSubview(web)
    observations = [web.observe(\.title, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.isLoading, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.url, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in self?.report() }]
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(nil); return }
      switch call.method {
      case "load":
        guard let input = call.arguments as? String, let url = URL(string: input), ["http", "https"].contains(url.scheme ?? "") else {
          result(FlutterError(code: "url", message: "网址无效", details: nil)); return
        }
        self.web.load(URLRequest(url: url))
      case "home": self.web.stopLoading(); self.web.loadHTMLString("", baseURL: nil)
      case "back": self.web.goBack()
      case "forward": self.web.goForward()
      case "reload": self.web.reload()
      case "stop": self.web.stopLoading()
      default: result(FlutterMethodNotImplemented); return
      }
      result(nil)
    }
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func layout() { super.layout(); web.frame = bounds }
  deinit { web.stopLoading(); channel.setMethodCallHandler(nil) }
  private func report(error: Error? = nil) {
    var event: [String: Any] = ["loading":web.isLoading,"back":web.canGoBack,"forward":web.canGoForward,"url":web.url?.absoluteString ?? "", "title":web.title ?? ""]
    if let error = error, (error as NSError).code != NSURLErrorCancelled { event["error"] = error.localizedDescription }
    channel.invokeMethod("event", arguments: event)
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { report(error: error) }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { report(error: error) }
  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    let scheme = navigationAction.request.url?.scheme ?? ""
    decisionHandler(["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel)
  }
  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
    return nil
  }
}

final class BrowserHoverHandler: NSObject, WKScriptMessageHandler {
  var onHover: ((String, String) -> Void)?
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let body = message.body as? [String: Any], let url = body["url"] as? String, let cursor = body["cursor"] as? String else { return }
    onHover?(String(url.prefix(4096)), cursor)
  }
}
