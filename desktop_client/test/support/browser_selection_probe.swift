import Cocoa
import WebKit
// INJECT_HANDLER
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let pasteboard = NSPasteboard.withUniqueName()
let handler = BrowserHoverHandler(pasteboard: pasteboard)
let config = WKWebViewConfiguration()
// INJECT_SCRIPT
config.userContentController.add(handler, contentWorld: .defaultClient, name: "browserHover")
config.userContentController.addUserScript(WKUserScript(source: hoverScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
let web = WKWebView(frame: NSRect(x:0,y:0,width:800,height:600), configuration:config)
let window = NSWindow(contentRect:NSRect(x:0,y:0,width:800,height:600), styleMask:.borderless, backing:.buffered, defer:false)
window.contentView = web
window.makeFirstResponder(web)
let keyMonitor = BrowserCopyKeyMonitor(web:web, selection:handler)
func copyKey(_ modifiers: NSEvent.ModifierFlags) {
  let event = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:modifiers, timestamp:ProcessInfo.processInfo.systemUptime,
    windowNumber:window.windowNumber, context:nil, characters:"c", charactersIgnoringModifiers:"c", isARepeat:false, keyCode:8)!
  NSApp.postEvent(event, atStart:false)
}
let expected = "网页选中文字 Copy 123"
let input = "输入框内容可复制"
var phase = 0
func check(_ condition: Bool, _ message: String) {
  if !condition { print("FAIL: \(message)"); exit(1) }
}
handler.onSelection = { selected in
  guard selected else { return }
  if phase == 0 && handler.selectedText == expected {
    check(pasteboard.string(forType:.string) == nil, "selection must not write clipboard")
    phase = 1
    copyKey(.command)
    DispatchQueue.main.asyncAfter(deadline: .now()+0.1) {
      check(pasteboard.string(forType:.string) == expected, "Command-C writes page text to actual pasteboard")
      pasteboard.clearContents()
      phase = 2
      web.evaluateJavaScript("getSelection().removeAllRanges(); const input=document.querySelector('input'); input.focus(); input.setSelectionRange(0,input.value.length);")
    }
  } else if phase == 2 && handler.selectedText == input {
    check(pasteboard.string(forType:.string) == nil, "input selection must not write clipboard")
    phase = 3
    copyKey(.control)
    DispatchQueue.main.asyncAfter(deadline: .now()+0.1) {
      check(pasteboard.string(forType:.string) == input, "Control-C writes input selection to actual pasteboard")
      pasteboard.clearContents()
      phase = 4
      handler.onCopyMenu?(12,14)
    }
  }
}
handler.onCopyMenu = { x,y in
  check(phase == 4 && x == 12 && y == 14, "context-menu request")
  handler.copySelection(nil)
  check(pasteboard.string(forType:.string) == input, "context-menu copy action")
  handler.clearSelection()
  check(handler.selectedText.isEmpty, "navigation clears stale selection")
  pasteboard.releaseGlobally()
  print("PASS: native webpage selection, input selection and explicit clipboard copy")
  exit(0)
}
class Delegate: NSObject, WKNavigationDelegate {
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    webView.evaluateJavaScript("const range=document.createRange();range.selectNodeContents(document.querySelector('#copy'));getSelection().removeAllRanges();getSelection().addRange(range);")
  }
}
let delegate=Delegate()
web.navigationDelegate=delegate
web.loadHTMLString("<html><body><p id='copy'>\(expected)</p><input value='\(input)'></body></html>",baseURL:nil)
DispatchQueue.main.asyncAfter(deadline:.now()+15) { print("FAIL: selection test timed out at phase \(phase)");exit(1) }
app.run()
