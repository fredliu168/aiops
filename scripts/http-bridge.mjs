import http from "node:http";
import {readFile} from "node:fs/promises";

const [mode, listenHost, portText, upstreamText] = process.argv.slice(2);
if (!["client", "gateway"].includes(mode) || (mode === "client" && listenHost !== "127.0.0.1")) {
  throw Error("Usage: node http-bridge.mjs client|gateway listen-address port http://upstream");
}
const upstream = new URL(upstreamText);
if (upstream.protocol !== "http:") throw Error("Expected an HTTP upstream");
const authority = listenHost + ":" + portText;
const pages = new Map();
if (mode === "client") {
  for (const [route, file, mime] of [
    ["/", "index.html", "text/html"],
    ["/app.js", "app.js", "text/javascript"],
    ["/playground.js", "playground.js", "text/javascript"],
    ["/vendor/xterm.js", "vendor/xterm.js", "text/javascript"],
    ["/vendor/addon-fit.js", "vendor/addon-fit.js", "text/javascript"],
    ["/vendor/xterm.css", "vendor/xterm.css", "text/css"],
    ["/vendor/marked.umd.js", "vendor/marked.umd.js", "text/javascript"],
    ["/vendor/purify.min.js", "vendor/purify.min.js", "text/javascript"],
  ]) {
    pages.set(route, {mime, data: await readFile(new URL("../web/" + file, import.meta.url))});
  }
}
const policy = "default-src 'self'; img-src 'self' data:; script-src 'self'; style-src 'self' 'unsafe-inline'; " +
  `connect-src 'self' ws://${authority} wss://${authority}; ` +
  "object-src 'none'; frame-ancestors 'none'; base-uri 'none'";

function allowed(req) {
  if (req.headers.host !== authority) return false;
  const origin = req.headers.origin;
  return !origin || origin === "http://" + authority || origin === "https://" + authority;
}

const server = http.createServer((req, res) => {
  res.setHeader("Cache-Control", "no-store");
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.setHeader("Content-Security-Policy", policy);
  const fail = status => { res.writeHead(status); res.end(); };
  if (!allowed(req)) return fail(403);
  const page = pages.get(req.url);
  if (page && req.method === "GET") {
    res.setHeader("Content-Type", page.mime + "; charset=utf-8");
    return res.end(page.data);
  }
  if (!["/v1/challenge", "/v1/call", "/v1/playground"].includes(req.url) || req.method !== "POST") return fail(404);
  if (req.url !== "/v1/challenge" && req.headers["content-type"] !== "application/json") return fail(415);
  const length = Number(req.headers["content-length"] ?? 0);
  if (req.headers["transfer-encoding"] || !Number.isSafeInteger(length) || length > 8 * 1024 * 1024) return fail(413);
  const streaming = req.url === "/v1/playground";
  const target = http.request(new URL(req.url, upstream), {
    method: "POST", headers: {"content-type":"application/json", "content-length": length},
    // Model replies can take a while; the terminal relay uses its own path.
    timeout: streaming ? 30 * 60 * 1000 : 60000
  }, reply => {
    // Only protocol JSON may reach the browser, never upstream scripts or response headers.
    res.writeHead(reply.statusCode, {
      "Content-Type": streaming ? "application/x-ndjson; charset=utf-8" : "application/json",
      ...(streaming ? {"Cache-Control":"no-store", "X-Accel-Buffering":"no"} : {}),
    });
    if (streaming) res.flushHeaders();
    reply.on("error", () => res.destroy());
    reply.pipe(res);
  });
  target.on("timeout", () => target.destroy());
  target.on("error", () => res.headersSent ? res.destroy() : fail(502));
  res.on("close", () => target.destroy());
  req.pipe(target);
});

// The encrypted terminal is a WebSocket: relay the upgrade handshake and the byte stream.
server.on("upgrade", (req, socket, head) => {
  socket.on("error", () => {});
  const url = new URL(req.url, "http://" + authority);
  if (url.pathname !== "/v1/term" || !allowed(req)) return socket.destroy();
  const target = http.request(new URL(req.url, upstream), {method: "GET", headers: {...req.headers}});
  target.end();
  target.on("upgrade", (reply, upstreamSocket, upstreamHead) => {
    let raw = `HTTP/1.1 101 ${reply.statusMessage}\r\n`;
    for (let i = 0; i < reply.rawHeaders.length; i += 2) raw += `${reply.rawHeaders[i]}: ${reply.rawHeaders[i + 1]}\r\n`;
    socket.write(raw + "\r\n");
    if (upstreamHead.length) socket.write(upstreamHead);
    if (head.length) upstreamSocket.write(head);
    socket.on("error", () => upstreamSocket.destroy());
    socket.on("close", () => upstreamSocket.destroy());
    upstreamSocket.on("error", () => socket.destroy());
    upstreamSocket.on("close", () => socket.destroy());
    upstreamSocket.pipe(socket);
    socket.pipe(upstreamSocket);
  });
  target.on("response", reply => {
    socket.end(`HTTP/1.1 ${reply.statusCode} ${reply.statusMessage}\r\n\r\n`);
    reply.resume();
  });
  target.on("error", () => socket.destroy());
  socket.on("close", () => target.destroy());
});

server.listen(Number(portText), listenHost);
