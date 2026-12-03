"""Fetch a public web page and keep its readable HTML and navigation links."""
import html
import http.client
import ipaddress
import json
import socket
import sys
from html.parser import HTMLParser
from urllib.parse import quote, urljoin, urlsplit, urlunsplit

LIMIT = 2 * 1024 * 1024
TAGS = set("p br hr h1 h2 h3 h4 h5 h6 ul ol li pre code blockquote strong em b i table thead tbody tr th td article section div span a".split())


class Reader(HTMLParser):
    def __init__(self, url):
        super().__init__()
        self.url = url
        self.parts = []
        self.title = []
        self.in_title = False
        self.skip = []

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style", "noscript", "iframe", "svg", "template"):
            self.skip.append(tag)
        if self.skip:
            return
        if tag == "title":
            self.in_title = True
        elif tag in TAGS:
            attr = ""
            if tag == "a":
                target = urljoin(self.url, dict(attrs).get("href") or "")
                if urlsplit(target).scheme in ("http", "https"):
                    attr = ' href="' + html.escape(target, quote=True) + '"'
            self.parts.append("<" + tag + attr + ">")

    def handle_endtag(self, tag):
        if self.skip:
            if self.skip[-1] == tag:
                self.skip.pop()
        elif tag == "title":
            self.in_title = False
        elif tag in TAGS:
            self.parts.append("</" + tag + ">")

    def handle_data(self, data):
        if not self.skip:
            if self.in_title:
                self.title.append(data)
            else:
                self.parts.append(html.escape(data))


def fetch(url):
    for _ in range(6):
        u = urlsplit(url)
        if u.scheme not in ("http", "https") or not u.hostname or u.username is not None or u.password is not None:
            raise ValueError("请输入不含账户信息的 HTTP 或 HTTPS 地址")
        host = u.hostname.encode("idna").decode("ascii")
        port = u.port or (443 if u.scheme == "https" else 80)
        if port not in (80, 443):
            raise ValueError("仅支持标准网页端口 80 和 443")
        # Pin a validated IPv4 address while retaining the hostname for TLS and Host.
        records = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)
        addresses = [ipaddress.ip_address(r[4][0]) for r in records]
        if not addresses or any(not ip.is_global or ip.is_multicast or ip.is_reserved for ip in addresses):
            raise ValueError("仅支持公网网页")
        cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
        conn = cls(host, port, timeout=8)
        conn._create_connection = lambda addr, timeout, source=None: socket.create_connection((str(addresses[0]), port), timeout)
        try:
            target = urlunsplit(("", "", u.path or "/", u.query, ""))
            conn.request("GET", quote(target, safe="/?&=;+,%:@!$'()*~-._"), headers={"User-Agent":"XingxunReader/1.0","Accept-Encoding":"identity"})
            res = conn.getresponse()
            if res.status in (301, 302, 303, 307, 308) and res.getheader("Location"):
                url = urljoin(url, res.getheader("Location"))
                continue
            mime = res.headers.get_content_type()
            if mime not in ("text/html", "application/xhtml+xml", "text/plain"):
                raise ValueError("该地址未返回网页或纯文本")
            body = res.read(LIMIT + 1)
            if len(body) > LIMIT:
                raise ValueError("页面超过 2 MiB")
            text = body.decode(res.headers.get_content_charset() or "utf-8", errors="replace")
            reader = Reader(url)
            if mime == "text/plain":
                reader.parts.append("<pre>" + html.escape(text) + "</pre>")
            else:
                reader.feed(text)
                reader.close()
            return dict(url=url, status=res.status, title="".join(reader.title).strip() or host, html="".join(reader.parts))
        finally:
            conn.close()
    raise ValueError("网页重定向次数过多")


try:
    print(json.dumps(fetch(sys.argv[1]), ensure_ascii=False))
except Exception as error:
    sys.exit(str(error))
