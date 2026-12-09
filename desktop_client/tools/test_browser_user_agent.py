"""Verify the production desktop Safari identity in HTTP and navigator.userAgent."""
import http.server
import os
from pathlib import Path
import subprocess
import tempfile
import threading

root = Path(__file__).resolve().parents[1]
source = (root / 'macos/Runner/MainFlutterWindow.swift').read_text()
identity = source[source.index('final class BrowserUserAgent {'):]
received = []
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        received.append(self.headers.get('User-Agent', ''))
        body = b'<html><head><title>User agent check</title></head><body>Desktop browser identity</body></html>'
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *_): pass
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
probe = '''import Cocoa
import WebKit
IDENTITY
let app=NSApplication.shared
app.setActivationPolicy(.accessory)
let config=WKWebViewConfiguration()
config.applicationNameForUserAgent=BrowserUserAgent.applicationName
let web=WKWebView(frame:NSRect(x:0,y:0,width:600,height:400),configuration:config)
class Delegate: NSObject, WKNavigationDelegate {
 func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
  webView.evaluateJavaScript("navigator.userAgent") {value,error in
   guard let ua=value as? String, error == nil else {exit(1)}
   print(ua);exit(0)
  }
 }
}
let delegate=Delegate();web.navigationDelegate=delegate
web.load(URLRequest(url:URL(string:CommandLine.arguments[1])!))
DispatchQueue.main.asyncAfter(deadline:.now()+12) {exit(1)}
app.run()
'''.replace('IDENTITY', identity)
try:
    with tempfile.TemporaryDirectory(prefix='browser-ua-') as directory:
        swift=Path(directory)/'probe.swift'; executable=Path(directory)/'probe'
        swift.write_text(probe)
        env={**os.environ, 'DEVELOPER_DIR':'/Applications/Xcode.app/Contents/Developer'}
        subprocess.run(['xcrun','swiftc',str(swift),'-o',str(executable)],env=env,check=True)
        navigator=subprocess.check_output([str(executable),f'http://127.0.0.1:{server.server_port}/'],env=env,text=True,timeout=20).strip()
        assert received and all(ua==navigator for ua in received)
        assert 'Version/' in navigator and 'Safari/' in navigator
        print('PASS: installed Safari version is present in both HTTP and navigator.userAgent')
finally:
    server.shutdown();server.server_close()
