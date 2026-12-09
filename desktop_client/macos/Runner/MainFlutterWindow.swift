import Cocoa
import Quartz
import FlutterMacOS
import ObjectiveC.runtime
import UniformTypeIdentifiers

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
    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
