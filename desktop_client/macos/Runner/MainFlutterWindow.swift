import Cocoa
import Quartz
import PDFKit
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
  private var mediaWindows: [URL: MediaWindow] = [:]
  private var previewSizeController: PreviewSizeController?
  private var clockTimer: Timer?

  private let clientTitle: String = {
    let name = "星巡 AI 智能运维"
    let info = Bundle.main.infoDictionary
    guard let version = info?["CFBundleShortVersionString"] as? String else { return name }
    let build = (info?["CFBundleVersion"] as? String).map { "+" + $0 } ?? ""
    return "\(name) v\(version)\(build)"
  }()

  private func updateTitleTime() {
    let now = Date()
    let parts = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute, .second], from: now)
    title = clientTitle + String(format: "   ·   %02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    clockTimer?.invalidate()
    let timer = Timer(timeInterval: Double(60 - (parts.second ?? 0)), repeats: false) { [weak self] _ in
      self?.updateTitleTime()
    }
    clockTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }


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

    let desktopChannel = FlutterMethodChannel(
      name: "xingxun/desktopFullscreen", binaryMessenger: flutterViewController.engine.binaryMessenger)
    var enteredByViewer = false
    desktopChannel.setMethodCallHandler { [weak self] call, result in
      guard let window = self, call.method == "set", let full = call.arguments as? Bool else {
        result(FlutterMethodNotImplemented)
        return
      }
      let current = window.styleMask.contains(.fullScreen)
      if full && !current {
        enteredByViewer = true
        window.toggleFullScreen(nil)
      } else if !full && enteredByViewer {
        enteredByViewer = false
        if current { window.toggleFullScreen(nil) }
      }
      result(nil)
    }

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
    let cinemaChannel = FlutterMethodChannel(name: "xingxun/cinema", binaryMessenger: flutterViewController.engine.binaryMessenger)
    previewChannel.setMethodCallHandler { [weak self] call, result in
      if ["restoreMedia", "hideMedia", "closeMedia"].contains(call.method),
         let raw = call.arguments as? String, let url = URL(string: raw) {
        if let window = self?.mediaWindows[url] {
          switch call.method {
          case "restoreMedia": window.restorePlayer()
          case "hideMedia": window.orderOut(nil)
          case "closeMedia": window.close()
          default: break
          }
        }
        result(nil)
        return
      }
      if call.method == "play", let parent = self,
         let args = call.arguments as? [String: Any],
         let name = args["name"] as? String,
         let raw = args["url"] as? String, let url = URL(string: raw),
         url.scheme == "http", url.host == "127.0.0.1" {
        func intArg(_ key: String) -> Int? {
          if let value = args[key] as? Int { return value }
          return (args[key] as? String).flatMap(Int.init)
        }
        let session = ((args["cinemaSession"] as? String) ?? (args["sessionId"] as? String) ?? "")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let start: Double
        if let value = args["startSeconds"] as? Double { start = value }
        else if let value = args["startSeconds"] as? Int { start = Double(value) }
        else { start = Double((args["startSeconds"] as? String) ?? "") ?? 0 }
        let window = MediaWindow(contentRect: NSRect(x: 0, y: 0, width: 864, height: 486),
          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        parent.mediaWindows[url] = window
        // Only when Dart started a cinema session for this playback. Without
        // one the window behaves exactly as before (no start offset, no
        // observers, no progress reports).
        let onProgress: ((Double, Double, Bool, Bool, Bool) -> Void)? = session.isEmpty ? nil
          : { time, duration, completed, playing, closed in
            var payload: [String: Any] = [
              "sessionId": session,
              "time": time,
              "duration": duration,
              "completed": completed,
              "playing": playing,
            ]
            if closed { payload["closed"] = true }
            cinemaChannel.invokeMethod("playback", arguments: payload)
          }
        window.play(url, name: name, canTranscode: (args["hls"] as? String) == "1",
                    english: (args["language"] as? String) == "en",
                    durationMS: intArg("durationMs"), shortSide: intArg("shortSide"),
                    startSeconds: start, cinemaSession: session.isEmpty ? nil : session,
                    onProgress: onProgress) {
          [weak parent] in
          parent?.mediaWindows.removeValue(forKey: url)
          result(nil)
        }
        return
      }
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
    flutterViewController.registrar(forPlugin: "XingxunOffice").register(
      OfficePreviewFactory(), withId: "xingxun/office")
    let pdfRegistrar = flutterViewController.registrar(forPlugin: "XingxunPDF")
    pdfRegistrar.register(FilePDFFactory(messenger: pdfRegistrar.messenger), withId: "xingxun/pdf")
    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
    // FlutterAppDelegate replaces the nib title during applicationWillFinishLaunching.
    DispatchQueue.main.async { [weak self] in self?.updateTitleTime() }
  }
}

// Quick Look needs a file URL for as long as the embedded view is alive.
private final class OfficePreviewContainer: NSView {
  var directory: URL?
  deinit {
    if let directory = directory { try? FileManager.default.removeItem(at: directory) }
  }
}

private final class OfficePreviewFactory: NSObject, FlutterPlatformViewFactory {
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let container = OfficePreviewContainer(frame: NSRect(x: 0, y: 0, width: 800, height: 580))
    guard let values = args as? [String: Any],
          let ext = values["extension"] as? String,
          ["doc", "docx", "docm", "xls", "xlsx", "xlsm"].contains(ext),
          let bytes = values["bytes"] as? FlutterStandardTypedData,
          let preview = QLPreviewView(frame: container.bounds, style: .normal) else {
      return NSTextField(wrappingLabelWithString: "无法打开文档预览")
    }
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                             attributes: [.posixPermissions: 0o700])
      container.directory = folder
      let url = folder.appendingPathComponent("preview." + ext)
      try bytes.data.write(to: url)
      preview.autoresizingMask = [.width, .height]
      preview.previewItem = url as NSURL
      container.addSubview(preview)
      return container
    } catch {
      return NSTextField(wrappingLabelWithString: "无法准备文档预览：" + error.localizedDescription)
    }
  }
}

// PDFKit supplies document scrolling, selection and zoom. Flutter owns the
// frame and its lifetime, so previewing a file never blocks the desktop.
final class FilePDFFactory: NSObject, FlutterPlatformViewFactory {
  let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger }
  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    guard let bytes = args as? FlutterStandardTypedData,
          let document = PDFDocument(data: bytes.data) else {
      return NSTextField(wrappingLabelWithString: "无法读取 PDF 文档")
    }
    let view = FilePDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 580))
    view.displayMode = .singlePageContinuous
    view.displayDirection = .vertical
    view.document = document
    view.autoScales = true
    let channel = FlutterMethodChannel(name: "xingxun/pdf/\(viewId)", binaryMessenger: messenger)
    view.channel = channel
    channel.setMethodCallHandler { [weak view] call, result in
      switch call.method {
      case "zoomIn": view?.zoomIn(nil)
      case "zoomOut": view?.zoomOut(nil)
      case "fit": view?.autoScales = true
      default: result(FlutterMethodNotImplemented); return
      }
      result(nil)
    }
    return view
  }
}

final class FilePDFView: PDFView {
  var channel: FlutterMethodChannel?
  deinit { channel?.setMethodCallHandler(nil) }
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
final class LocalBrowserView: NSView {
  fileprivate let channel: FlutterMethodChannel
  private let store = WKWebsiteDataStore.nonPersistent()
  private var tabs = [Int: LocalBrowserTab]()
  private var nextPopupID = -1
  fileprivate private(set) var active: LocalBrowserTab?
  private var copyKeyMonitor: BrowserCopyKeyMonitor?

  init(id: Int64, messenger: FlutterBinaryMessenger, port: Int, password: String) {
    channel = FlutterMethodChannel(name: "xingxun/browser/\(id)", binaryMessenger: messenger)
    var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!))
    proxy.allowFailover = false
    proxy.applyCredential(username: "browser", password: password)
    store.proxyConfigurations = [proxy]
    super.init(frame: .zero)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(nil); return }
      if call.method == "hideTabs" {
        self.hideActive()
        result(nil)
        return
      }
      guard let args = call.arguments as? [String: Any], let id = args["tabId"] as? Int else {
        result(FlutterError(code: "tab", message: "缺少标签页编号", details: nil))
        return
      }
      switch call.method {
      case "selectTab":
        self.select(id)
      case "closeTab", "home":
        if self.active?.id == id { self.hideActive() }
        self.tabs.removeValue(forKey: id)
      case "load":
        guard let input = args["url"] as? String, let url = URL(string: input),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
          result(FlutterError(code: "url", message: "网址无效", details: nil)); return
        }
        let tab = self.tabs[id] ?? self.create(id, configuration: WKWebViewConfiguration())
        tab.hoverHandler.clearSelection()
        tab.web.load(URLRequest(url: url))
      case "copy": self.tabs[id]?.hoverHandler.copySelection(nil)
      case "back": self.tabs[id]?.web.goBack()
      case "forward": self.tabs[id]?.web.goForward()
      case "reload": self.tabs[id]?.web.reload()
      case "stop": self.tabs[id]?.web.stopLoading()
      default: result(FlutterMethodNotImplemented); return
      }
      result(nil)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  deinit { channel.setMethodCallHandler(nil) }

  private func create(_ id: Int, configuration config: WKWebViewConfiguration) -> LocalBrowserTab {
    config.websiteDataStore = store
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    let tab = LocalBrowserTab(id: id, owner: self, configuration: config)
    tabs[id] = tab
    return tab
  }

  // Only the selected WKWebView participates in AppKit layout and keyboard focus.
  // Keep the others alive, with their scroll positions, forms and back lists.
  private func hideActive() {
    guard let tab = active else { return }
    copyKeyMonitor = nil
    active = nil
    tab.releaseFocus()
    tab.web.removeFromSuperview()
    tab.event(["type": "hover", "url": "", "cursor": "basic"])
  }

  private func select(_ id: Int) {
    guard active?.id != id else { return }
    hideActive()
    let tab = tabs[id] ?? create(id, configuration: WKWebViewConfiguration())
    active = tab
    tab.web.frame = bounds
    addSubview(tab.web)
    copyKeyMonitor = BrowserCopyKeyMonitor(web: tab.web, selection: tab.hoverHandler) { [weak self] action in
      guard let self = self, self.active?.id == id else { return }
      if action == "address" { self.active?.releaseFocus() }
      self.channel.invokeMethod("shortcut", arguments: ["tabId": id, "action": action])
    }
  }

  // Flutter owns nonnegative IDs. Register WebKit-created pages before WebKit
  // starts reporting their navigation, then wait for Flutter's selectTab.
  fileprivate func popup(from source: LocalBrowserTab, url: URL?, configuration: WKWebViewConfiguration) -> WKWebView? {
    guard source === active else { return nil }
    let id = nextPopupID
    nextPopupID -= 1
    let tab = create(id, configuration: configuration)
    channel.invokeMethod("newTab", arguments: ["tabId": id, "sourceId": source.id, "url": url?.absoluteString ?? ""])
    return tab.web
  }
}

@available(macOS 14.0, *)
private final class LocalBrowserTab: NSObject, WKNavigationDelegate, WKUIDelegate {
  let id: Int
  let web: WKWebView
  let hoverHandler = BrowserHoverHandler()
  private weak var owner: LocalBrowserView?
  private var observations: [NSKeyValueObservation] = []

  init(id: Int, owner: LocalBrowserView, configuration config: WKWebViewConfiguration) {
    self.id = id
    self.owner = owner
    config.applicationNameForUserAgent = BrowserUserAgent.applicationName
    // Popup configurations inherit the opener's controller. Isolate message
    // handlers so a background document cannot change another tab's selection.
    config.userContentController = WKUserContentController()
    // Prevent WebRTC from opening UDP routes outside the TCP proxy.
    let script = "Object.defineProperty(window, 'RTCPeerConnection', {value: undefined, configurable: false}); Object.defineProperty(window, 'webkitRTCPeerConnection', {value: undefined, configurable: false});"
    config.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    config.userContentController.add(hoverHandler, contentWorld: .defaultClient, name: "browserHover")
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
        function selectedText() {
          const input = document.activeElement;
          if (input && ['INPUT', 'TEXTAREA'].includes(input.tagName) && input.type !== 'password' && typeof input.selectionStart === 'number') {
            return input.value.slice(input.selectionStart, input.selectionEnd);
          }
          return window.getSelection()?.toString() || '';
        }
        function selection() {
          const text = selectedText();
          window.webkit.messageHandlers.browserHover.postMessage({type:'selection', text});
        }
        document.addEventListener('keydown', event => {
          if (!event.isTrusted) return;
          if (!(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey || event.key.toLowerCase() !== 'c') return;
          const text = selectedText();
          if (!text) return;
          event.preventDefault();
          event.stopPropagation();
          window.webkit.messageHandlers.browserHover.postMessage({type:'copy', text});
        }, true);
        document.addEventListener('selectionchange', selection);
        document.addEventListener('select', selection, true);
        document.addEventListener('contextmenu', event => {
          if (!event.isTrusted) return;
          const text = selectedText();
          if (!text) return;
          event.preventDefault();
          window.webkit.messageHandlers.browserHover.postMessage({type:'copyMenu', text, x:event.clientX, y:event.clientY});
        });
      })();
      """
    config.userContentController.addUserScript(WKUserScript(source: hoverScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
    web = WKWebView(frame: owner.bounds, configuration: config)
    super.init()
    hoverHandler.onHover = { [weak self] url, cursor in
      guard let self = self, self.owner?.active === self else { return }
      switch cursor {
      case "click": NSCursor.pointingHand.set()
      case "text": NSCursor.iBeam.set()
      default: NSCursor.arrow.set()
      }
      self.event(["type":"hover", "url":url, "cursor":cursor])
    }
    hoverHandler.onSelection = { [weak self] selected in
      self?.event(["type":"selection", "selected":selected])
    }
    hoverHandler.onCopyMenu = { [weak self] x, y in
      guard let self = self, self.owner?.active === self else { return }
      let menu = NSMenu()
      let copy = NSMenuItem(title: "复制", action: #selector(BrowserHoverHandler.copySelection(_:)), keyEquivalent: "")
      copy.target = self.hoverHandler
      menu.addItem(copy)
      menu.popUp(positioning: nil, at: NSPoint(x: x, y: self.web.isFlipped ? y : self.web.bounds.height-y), in: self.web)
    }
    web.navigationDelegate = self
    web.uiDelegate = self
    web.autoresizingMask = [.width, .height]
    observations = [web.observe(\.title, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.isLoading, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.url, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in self?.report() },
      web.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in self?.report() }]
  }

  deinit {
    observations.removeAll()
    web.stopLoading()
  }

  func releaseFocus() {
    if let window = web.window, let responder = window.firstResponder as? NSView,
       responder.isDescendant(of: web) {
      window.makeFirstResponder(window.contentView)
    }
  }

  func event(_ details: [String: Any]) {
    var arguments = details
    arguments["tabId"] = id
    owner?.channel.invokeMethod("event", arguments: arguments)
  }

  private func report(error: Error? = nil) {
    var event: [String: Any] = ["loading":web.isLoading,"back":web.canGoBack,"forward":web.canGoForward,"url":web.url?.absoluteString ?? "", "title":web.title ?? ""]
    // A navigation converted to a download interrupts the provisional page
    // load. The download delegate reports any actual transfer failure.
    if let failure = error as NSError?,
       !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled),
       !(failure.domain == "WebKitErrorDomain" && failure.code == 102) {
      event["error"] = failure.localizedDescription
    }
    self.event(event)
  }
  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    hoverHandler.clearSelection()
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { report(error: error) }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { report(error: error) }
  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let owner = owner, let url = navigationAction.request.url,
          let scheme = url.scheme?.lowercased(), Self.allowedSchemes.contains(scheme) else {
      decisionHandler(.cancel)
      return
    }
    let policy: WKNavigationActionPolicy = navigationAction.shouldPerformDownload ? .download : .allow
    // WebKit reports the middle mouse button as a bit mask (1 << 2).
    if policy == .allow, navigationAction.targetFrame != nil, navigationAction.navigationType == .linkActivated,
       navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == 4 {
      decisionHandler(.cancel)
      owner.popup(from: self, url: url, configuration: WKWebViewConfiguration())?.load(navigationAction.request)
      return
    }
    if ["http", "https"].contains(scheme), ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "") {
      owner.channel.invokeMethod("loopback", arguments: ["tabId":id, "url":url.absoluteString]) { [weak self] result in
        if let error = result as? FlutterError {
          self?.event(["error":error.message ?? "无法建立服务器 localhost 映射", "url":url.absoluteString, "loading":false])
          decisionHandler(.cancel)
        } else { decisionHandler(self != nil && (result as? Bool) == true ? policy : .cancel) }
      }
      return
    }
    decisionHandler(policy)
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
               decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
    let http = navigationResponse.response as? HTTPURLResponse
    let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")?
      .components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if disposition == "attachment" || !navigationResponse.canShowMIMEType {
      decisionHandler(.download)
    } else {
      decisionHandler(.allow)
    }
  }

  func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
    BrowserDownloads.shared.start(download, channel: owner?.channel)
  }

  func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
    BrowserDownloads.shared.start(download, channel: owner?.channel)
  }

  private static let allowedSchemes = ["http", "https", "about", "data", "blob"]

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    let url = navigationAction.request.url
    if let url = url, !Self.allowedSchemes.contains(url.scheme?.lowercased() ?? "") { return nil }
    return owner?.popup(from: self, url: url, configuration: configuration)
  }

  func webViewDidClose(_ webView: WKWebView) {
    owner?.channel.invokeMethod("closeTab", arguments: ["tabId": id])
  }
}

// WebKit keeps the original request, cookies, proxy and blob URL context.
// Retain downloads independently of their originating tab.
@available(macOS 14.0, *)
private final class BrowserDownloads: NSObject, WKDownloadDelegate {
  static let shared = BrowserDownloads()
  private struct Transfer {
    let folder: URL
    let target: URL
    let replacing: Bool
    let expected: Int64
    var received: Int64 = -1
    var total: Int64 = -1
    var partial: URL { folder.appendingPathComponent("attachment") }
  }
  private var active = Set<WKDownload>()
  private var transfers = [WKDownload: Transfer]()

  private var channels = [WKDownload: FlutterMethodChannel]()
  private var ticker: Timer?

  func start(_ download: WKDownload, channel: FlutterMethodChannel?) {
    channels[download] = channel
    active.insert(download)
    download.delegate = self
  }

  // Sample all transfers together. WebKit can update Progress much faster
  // than the UI needs, and some responses never report a content length.
  private func startProgress() {
    updateProgress()
    guard ticker == nil else { return }
    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      DispatchQueue.main.async { self?.updateProgress() }
    }
    ticker = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func updateProgress() {
    for (download, var transfer) in transfers {
      let progress = download.progress
      let total = progress.totalUnitCount > 0 ? progress.totalUnitCount : transfer.expected
      let received = max(0, progress.completedUnitCount)
      guard received != transfer.received || total != transfer.total else { continue }
      transfer.received = received
      transfer.total = total
      transfers[download] = transfer
      report(download, transfer, "running")
    }
  }

  private func report(_ download: WKDownload, _ transfer: Transfer, _ state: String) {
    channels[download]?.invokeMethod("download", arguments: [
      "id": transfer.folder.lastPathComponent, "name": transfer.target.lastPathComponent,
      "received": transfer.received, "total": transfer.total, "state": state
    ])
  }

  private func releaseDownload(_ download: WKDownload) {
    active.remove(download)
    channels.removeValue(forKey: download)
    if transfers.isEmpty {
      ticker?.invalidate()
      ticker = nil
    }
  }

  func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
    let panel = NSSavePanel()
    panel.title = "保存下载文件"
    panel.canCreateDirectories = true
    panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    let name = (suggestedFilename as NSString).lastPathComponent
    panel.nameFieldStringValue = ["", ".", "..", "/"].contains(name) ? "附件" : name
    panel.begin { result in
      guard result == .OK, let target = panel.url, self.active.contains(download) else {
        self.releaseDownload(download)
        completionHandler(nil)
        return
      }
      // WebKit requires a nonexistent destination. Preserve any existing
      // file until the whole download has completed successfully.
      let fm = FileManager.default
      let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let transfer = Transfer(folder: folder, target: target, replacing: fm.fileExists(atPath: target.path),
                                expected: response.expectedContentLength)
        self.transfers[download] = transfer
        self.startProgress()
        completionHandler(transfer.partial)
      } catch {
        self.releaseDownload(download)
        completionHandler(nil)
        self.showFailure(error)
      }
    }
  }

  func downloadDidFinish(_ download: WKDownload) {
    defer { releaseDownload(download) }
    guard var transfer = transfers.removeValue(forKey: download) else { return }
    let fm = FileManager.default
    defer { try? fm.removeItem(at: transfer.folder) }
    do {
      let size = (try? fm.attributesOfItem(atPath: transfer.partial.path)[.size] as? NSNumber)?.int64Value
      transfer.received = size ?? download.progress.completedUnitCount
      if transfer.replacing {
        _ = try fm.replaceItemAt(transfer.target, withItemAt: transfer.partial)
      } else {
        try fm.moveItem(at: transfer.partial, to: transfer.target)
      }
      report(download, transfer, "done")
    } catch {
      report(download, transfer, "failed")
      showFailure(error)
    }
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    guard active.contains(download) else { return }
    defer { releaseDownload(download) }
    if let transfer = transfers.removeValue(forKey: download) {
      report(download, transfer, (error as NSError).code == NSURLErrorCancelled ? "cancelled" : "failed")
      try? FileManager.default.removeItem(at: transfer.folder)
    }
    if (error as NSError).code != NSURLErrorCancelled { showFailure(error) }
  }

  private func showFailure(_ error: Error) {
    let alert = NSAlert()
    alert.messageText = "下载失败"
    alert.informativeText = error.localizedDescription
    alert.runModal()
  }
}

final class BrowserHoverHandler: NSObject, WKScriptMessageHandler {
  var onHover: ((String, String) -> Void)?
  var onSelection: ((Bool) -> Void)?
  var onCopyMenu: ((Double, Double) -> Void)?
  private(set) var selectedText = ""
  private let pasteboard: NSPasteboard
  init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard; super.init() }
  func clearSelection() { selectedText = ""; onSelection?(false) }
  @objc func copySelection(_ sender: Any?) {
    guard !selectedText.isEmpty else { return }
    pasteboard.clearContents()
    pasteboard.setString(selectedText, forType: .string)
  }
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let body = message.body as? [String: Any] else { return }
    if let type = body["type"] as? String, ["selection", "copyMenu", "copy"].contains(type), let text = body["text"] as? String {
      selectedText = text
      onSelection?(!text.isEmpty)
      if type == "copy" { copySelection(nil) }
      if type == "copyMenu", let x = body["x"] as? Double, let y = body["y"] as? Double { onCopyMenu?(x, y) }
      return
    }
    guard let url = body["url"] as? String, let cursor = body["cursor"] as? String else { return }
    onHover?(String(url.prefix(4096)), cursor)
  }
}

/// Keep browser shortcuts scoped to the WebKit first-responder subtree.
final class BrowserCopyKeyMonitor {
  private var monitor: Any?
  init(web: WKWebView, selection: BrowserHoverHandler, shortcut: ((String) -> Void)? = nil) {
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak web, weak selection] event in
      guard let web = web, let selection = selection, let window = web.window,
            event.window === window, !web.isHiddenOrHasHiddenAncestor,
            let responder = window.firstResponder as? NSView,
            responder.isDescendant(of: web) else { return event }
      let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
      let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
      if key == "c", modifiers == .command || modifiers == .control, !selection.selectedText.isEmpty {
        selection.copySelection(nil)
        return nil
      }
      guard let shortcut = shortcut else { return event }
      if modifiers == .command, let action = ["t": "new", "w": "close", "l": "address"][key] {
        if !event.isARepeat { shortcut(action) }
        return nil
      }
      if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift] {
        shortcut(modifiers.contains(.shift) ? "previous" : "next")
        return nil
      }
      return event
    }
  }
  deinit { if let monitor = monitor { NSEvent.removeMonitor(monitor) } }
}

/// WKWebView omits Safari's Version token by default. Report the installed
/// Safari version so sites can correctly classify the system WebKit engine.
final class BrowserUserAgent {
  static var applicationName: String {
    let urls = [NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari"),
      URL(fileURLWithPath: "/Applications/Safari.app"), URL(fileURLWithPath: "/System/Applications/Safari.app")]
    for case let url? in urls {
      if let bundle = Bundle(url: url), let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        version.range(of: "^[0-9]+(?:\\.[0-9]+){0,3}$", options: .regularExpression) != nil {
        return "Version/\(version) Safari/605.1.15"
      }
    }
    return "Safari/605.1.15"
  }
}
