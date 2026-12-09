import Cocoa
import WebKit
import Network
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
class Delegate: NSObject, WKNavigationDelegate {
 func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
  webView.evaluateJavaScript("document.documentElement.outerHTML") { value, error in
    if let html = value as? String, html.count > 100 { print("PASS: WebKit loaded webpage through actual Dart/server proxy");exit(0) }
    print("FAIL body: \(String(describing:value)) error: \(String(describing:error))");exit(1)
  }
 }
 func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if (error as NSError).code != NSURLErrorCancelled { print("FAIL \(error)");exit(1) } }
}
let port = UInt16(CommandLine.arguments[1])!
let config = WKWebViewConfiguration()
let store = WKWebsiteDataStore.nonPersistent()
var proxy = ProxyConfiguration(socksv5Proxy:.hostPort(host:"127.0.0.1",port:NWEndpoint.Port(rawValue:port)!))
proxy.allowFailover=false
proxy.applyCredential(username:"browser",password:CommandLine.arguments[2])
store.proxyConfigurations=[proxy];config.websiteDataStore=store
let web = WKWebView(frame:NSRect(x:0,y:0,width:800,height:600),configuration:config)
let delegate=Delegate();web.navigationDelegate=delegate
web.load(URLRequest(url:URL(string:CommandLine.arguments[3])!))
if CommandLine.arguments.count > 4 {
 DispatchQueue.main.asyncAfter(deadline: .now()+0.03) {
  web.stopLoading()
  web.load(URLRequest(url:URL(string:CommandLine.arguments[3])!))
 }
}
DispatchQueue.main.asyncAfter(deadline:.now()+25) {print("FAIL timeout");exit(1)}
app.run()
