import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {randomBytes} from "node:crypto";
import {createServer} from "node:http";
import {mkdtemp, mkdir, writeFile, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {once} from "node:events";
import {createServer as createNetServer} from "node:net";
import {call, importSecret} from "../web/app.js";

// 外部片库（docs/cinema-experience.md 第 5 节）HTTP 集成测试：
// 真实启动服务端，走加密 /v1/call，并使用脚本内的 WebDAV 模拟服务器
// 覆盖 save/list/page/read/stat/update/delete 以及全部校验路径。

// ---------- WebDAV 模拟服务器 ----------
const files = new Map([
  ["/dav/Movies/A.mp4", {data: Buffer.from("aaaa"), mtime: 1700000000000, etag: '"a1"'}],
  ["/dav/Movies/B.txt", {data: Buffer.from("bbbbbb"), mtime: 1700000000000, etag: '"b1"'}],
  ["/dav/Movies/Movie One.mkv", {data: Buffer.from("0123456789abcdef"), mtime: 1700000000000, etag: '"m1"'}],
  ["/dav/Movies/Sub/Episode.mp4", {data: Buffer.from("ep"), mtime: 1700000000000, etag: '"e1"'}],
  ["/dav/Movies/.hidden.mkv", {data: Buffer.from("hidden"), mtime: 1700000000000, etag: '"h1"'}],
]);
const mock = {requireAuth: false, ignoreRange: false, fullUrls: false, lastRange: null};
const encodePath = path => path.split("/").map(encodeURIComponent).join("/");
const xmlEscape = text => String(text).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

function isDirectory(path) {
  if (path === "/dav" || path === "/") return true;
  const prefix = path + "/";
  return [...files.keys()].some(key => key.startsWith(prefix));
}

function propfindXml(path, depth, host) {
  const dir = isDirectory(path);
  const entries = [];
  if (dir) {
    entries.push({path, isDir: true});
    if (depth > 0) {
      const prefix = (path === "/" ? "" : path) + "/";
      const dirs = new Set();
      for (const key of files.keys()) {
        if (!key.startsWith(prefix)) continue;
        const rest = key.slice(prefix.length);
        if (!rest) continue;
        const slash = rest.indexOf("/");
        if (slash === -1) entries.push({path: key, isDir: false});
        else {
          const child = prefix + rest.slice(0, slash);
          if (!dirs.has(child)) {
            dirs.add(child);
            entries.push({path: child, isDir: true});
          }
        }
      }
    }
  } else if (files.has(path)) {
    entries.push({path, isDir: false});
  } else {
    return null;
  }
  const hrefFor = (entryPath, isDir) => {
    if (mock.fullUrls) return `http://${host}${encodePath(entryPath)}${isDir ? "/" : ""}`;
    return encodePath(entryPath) + (isDir ? "/" : "");
  };
  const responses = entries.map(({path: entryPath, isDir}) => {
    const file = files.get(entryPath);
    const name = entryPath.slice(entryPath.lastIndexOf("/") + 1);
    const props = [];
    if (isDir) props.push("<d:resourcetype><d:collection/></d:resourcetype>");
    else props.push("<d:resourcetype/>");
    if (!isDir && file) {
      props.push(`<d:getcontentlength>${file.data.length}</d:getcontentlength>`);
      props.push(`<d:getetag>${xmlEscape(file.etag)}</d:getetag>`);
    }
    if (file) props.push(`<d:getlastmodified>${new Date(file.mtime).toUTCString()}</d:getlastmodified>`);
    return `<d:response><d:href>${xmlEscape(hrefFor(entryPath, isDir))}</d:href><d:propstat><d:prop><d:displayname>${xmlEscape(name)}</d:displayname>${props.join("")}</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>`;
  });
  return `<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">${responses.join("")}</d:multistatus>`;
}

const dav = createServer(async (req, res) => {
  if (mock.requireAuth) {
    const expected = "Basic " + Buffer.from("alice:s3cret").toString("base64");
    if (req.headers.authorization !== expected) {
      res.writeHead(401, {"www-authenticate": 'Basic realm="dav"'});
      res.end();
      return;
    }
  }
  const url = new URL(req.url, "http://127.0.0.1");
  const raw = decodeURIComponent(url.pathname).replace(/\/+$/, "");
  const path = raw === "" ? "/" : raw;
  if (req.method === "PROPFIND") {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const depth = Number(req.headers.depth ?? 1);
    const xml = propfindXml(path, Number.isFinite(depth) ? depth : 1, req.headers.host);
    if (xml === null) {
      res.writeHead(404);
      res.end();
      return;
    }
    res.writeHead(207, {"content-type": "application/xml; charset=utf-8"});
    res.end(xml);
    return;
  }
  if (req.method === "GET" || req.method === "HEAD") {
    const file = files.get(path);
    if (!file) {
      res.writeHead(404);
      res.end();
      return;
    }
    const total = file.data.length;
    mock.lastRange = req.headers.range ?? null;
    let start = 0;
    let end = total;
    let status = 200;
    const range = req.headers.range;
    if (range && !mock.ignoreRange) {
      const match = /^bytes=(\d+)-(\d*)$/.exec(range);
      if (match) {
        start = Number(match[1]);
        if (start >= total) {
          res.writeHead(416);
          res.end();
          return;
        }
        end = match[2] === "" ? total : Math.min(total, Number(match[2]) + 1);
        status = 206;
      }
    }
    const headers = {
      "content-type": "application/octet-stream",
      "content-length": String(end - start),
      etag: file.etag,
      "last-modified": new Date(file.mtime).toUTCString(),
      "accept-ranges": "bytes",
    };
    if (status === 206) headers["content-range"] = `bytes ${start}-${end - 1}/${total}`;
    res.writeHead(status, headers);
    res.end(req.method === "HEAD" ? undefined : file.data.subarray(start, end));
    return;
  }
  res.writeHead(405);
  res.end();
});
dav.listen(0, "127.0.0.1");
await once(dav, "listening");
const davPort = dav.address().port;
const davBase = `http://127.0.0.1:${davPort}/dav`;

// ---------- 启动星巡服务端 ----------
const probe = createNetServer().listen(0, "127.0.0.1");
await once(probe, "listening");
const port = probe.address().port;
await new Promise(resolve => probe.close(resolve));
const base = "http://127.0.0.1:" + port;
const dir = await mkdtemp(join(tmpdir(), "xingxun-external-"));
const secret = randomBytes(32).toString("hex");
let child;
try {
  await mkdir(join(dir, "data"));
  await writeFile(join(dir, "key"), secret, {mode: 0o600});
  child = spawn("target/debug/xingxun-aiops", [], {
    env: {...process.env, LISTEN: "127.0.0.1:" + port, KEY_FILE: join(dir, "key"), FILE_ROOT: join(dir, "data")},
  });
  let ready = false;
  for (let i = 0; i < 150; i++) {
    try {ready = (await fetch(base + "/health")).ok;} catch {}
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve, 30));
  }
  assert.ok(ready, "server should start");
  const key = await importSecret(secret);
  const external = request => call(key, {op: "external", request}, base);
  const rejected = async (request, pattern) => {
    await assert.rejects(external(request), error => {
      assert.match(error.message, pattern);
      return true;
    });
  };
  const save = async fields => {
    const reply = await external({action: "save_source", ...fields});
    return reply.source;
  };
  const secondPass = "0123456789abcdef";

  // ---------- 校验 ----------
  assert.deepEqual(await external({action: "list_sources"}), {sources: []});
  await rejected({action: "no_such_action"}, /请求格式无效/);
  await rejected({action: "save_source", name: "", protocol: "webdav", url: davBase}, /名称长度/);
  await rejected({action: "save_source", name: "x".repeat(49), protocol: "webdav", url: davBase}, /名称长度/);
  await rejected({action: "save_source", name: "NAS", protocol: "ftp", url: davBase}, /protocol/);
  await rejected({action: "save_source", name: "NAS", protocol: "webdav", url: "ftp://nas.example.com/dav"}, /http:\/\/ 或 https:\/\//);
  await rejected({action: "save_source", name: "NAS", protocol: "webdav", url: "https://alice:s3cret@nas.example.com/dav"}, /用户名或密码/);
  await rejected({action: "save_source", name: "NAS", protocol: "webdav", url: davBase + "?x=1"}, /查询参数/);
  await rejected({action: "save_source", name: "NAS", protocol: "webdav", url: davBase + "#part"}, /片段/);
  await rejected({action: "save_source", name: "NAS", protocol: "webdav", url: davBase, root: "/Movies"}, /相对路径/);
  await rejected({action: "save_source", name: "NAS", protocol: "webdav", url: davBase, root: "Movies/../Private"}, /\.\./);
  await rejected({action: "save_source", name: "NAS", protocol: "smb", url: "smb://nas.local"}, /SMB/);
  await rejected({action: "save_source", name: "NAS", protocol: "smb", url: "smb://nas.local/share/sub"}, /SMB/);
  await rejected({action: "save_source", name: "NAS", protocol: "smb", url: "smb://user@nas.local/share"}, /用户名或密码/);
  await rejected({action: "delete_source", id: "ffffffffffffffff"}, /不存在/);
  assert.deepEqual(await external({action: "list_sources"}), {sources: []}, "invalid saves persist nothing");

  // ---------- 创建 / 列表 ----------
  const created = await save({name: "Mock NAS", protocol: "webdav", url: davBase + "/", username: "alice", password: "s3cret", root: "Movies/"});
  const id = created.id;
  assert.match(id, /^[0-9a-f]{16}$/);
  assert.equal(created.name, "Mock NAS");
  assert.equal(created.protocol, "webdav");
  assert.equal(created.url, davBase);
  assert.equal(created.root, "Movies");
  assert.equal(created.username, "alice");
  assert.equal(created.has_password, true);
  assert.ok(created.created_at > 0 && created.updated_at >= created.created_at);
  assert.deepEqual(Object.keys(created).sort(), ["created_at", "has_password", "id", "name", "protocol", "root", "updated_at", "url", "username"]);
  assert.ok(!JSON.stringify(created).includes("s3cret"), "save response must not leak the password");
  {
    const listed = await external({action: "list_sources"});
    assert.equal(listed.sources.length, 1);
    assert.deepEqual(listed.sources[0], created);
    assert.ok(!JSON.stringify(listed).includes("s3cret"));
  }

  // ---------- page：排序、游标、隐藏项、目录 ----------
  {
    const first = await external({action: "page", id, limit: 2});
    assert.deepEqual(first.entries.map(entry => entry.name), ["A.mp4", "B.txt"]);
    assert.equal(first.next, "B.txt");
    assert.equal(first.entries[0].kind, "file");
    assert.equal(first.entries[0].bytes, 4);
    assert.equal(first.entries[0].modified, 1700000000000);
    const second = await external({action: "page", id, after: first.next, limit: 2});
    assert.deepEqual(second.entries.map(entry => entry.name), ["Movie One.mkv", "Sub"]);
    assert.equal(second.next, null);
    assert.equal(second.entries[1].kind, "dir");
    assert.ok(!("bytes" in second.entries[1]), "directories have no bytes");
    const last = await external({action: "page", id, after: "Sub"});
    assert.deepEqual(last, {entries: [], next: null});
    const all = await external({action: "page", id});
    assert.deepEqual(all.entries.map(entry => entry.name), ["A.mp4", "B.txt", "Movie One.mkv", "Sub"]);
    assert.ok(all.entries.every(entry => !entry.name.startsWith(".")), "dot entries are hidden");
    const root = await external({action: "page", id});
    assert.equal(root.entries.length, 4);
  }
  // 完整 URL 的 href 同样能解析并剥离配置的基础路径。
  mock.fullUrls = true;
  {
    const all = await external({action: "page", id});
    assert.deepEqual(all.entries.map(entry => entry.name), ["A.mp4", "B.txt", "Movie One.mkv", "Sub"]);
  }
  mock.fullUrls = false;
  await rejected({action: "page", id, limit: 0}, /limit/);
  await rejected({action: "page", id, limit: 101}, /limit/);
  await rejected({action: "page", id, path: "../x"}, /\.\./);
  await rejected({action: "page", id: "ffffffffffffffff"}, /不存在/);

  // ---------- stat / read ----------
  {
    const stat = await external({action: "stat", id, path: "Movie One.mkv"});
    assert.deepEqual(stat, {total: 16, modified: 1700000000000, version: '"m1"'});
    await rejected({action: "stat", id, path: "Sub"}, /只支持普通文件/);
    await rejected({action: "stat", id, path: "Missing.mkv"}, /不存在/);
    const read = await external({action: "read", id, path: "Movie One.mkv", offset: 5, limit: 5});
    assert.equal(read.offset, 5);
    assert.equal(read.bytes, 5);
    assert.equal(read.total, 16);
    assert.equal(read.version, '"m1"');
    assert.equal(Buffer.from(read.data, "base64").toString(), "56789");
    assert.match(mock.lastRange, /^bytes=5-/);
    const tail = await external({action: "read", id, path: "Movie One.mkv", offset: 12});
    assert.equal(Buffer.from(tail.data, "base64").toString(), "cdef");
    assert.equal(tail.bytes, 4);
    const whole = await external({action: "read", id, path: "Movie One.mkv"});
    assert.equal(Buffer.from(whole.data, "base64").toString(), secondPass);
    assert.equal(whole.offset, 0);
    assert.equal(whole.bytes, 16);
    const beyond = await external({action: "read", id, path: "Movie One.mkv", offset: 100});
    assert.deepEqual(beyond, {data: "", offset: 100, bytes: 0, total: 16, version: '"m1"'});
    await rejected({action: "read", id, path: "Sub"}, /只支持普通文件/);
    await rejected({action: "read", id, path: "Movie One.mkv", limit: 8 * 1024 * 1024 + 1}, /limit/);
    await rejected({action: "read", id, path: "Movie One.mkv", limit: 0}, /limit/);
    await rejected({action: "read", id, path: "Movie One.mkv", offset: -1}, /offset/);
    await rejected({action: "read", id, path: "../secret"}, /\.\./);
  }
  // 服务器忽略 Range 时，网关自行截取 200 响应。
  mock.ignoreRange = true;
  {
    const read = await external({action: "read", id, path: "Movie One.mkv", offset: 5, limit: 5});
    assert.equal(Buffer.from(read.data, "base64").toString(), "56789");
    assert.equal(read.bytes, 5);
    assert.equal(read.total, 16);
    const whole = await external({action: "read", id, path: "Movie One.mkv"});
    assert.equal(whole.bytes, 16);
  }
  mock.ignoreRange = false;

  // ---------- 密码更新语义 + 认证 ----------
  mock.requireAuth = true;
  {
    // 正确密码可以通过认证。
    assert.equal((await external({action: "page", id})).entries.length, 4);
    // 不带 password 的更新保留旧密码。
    const kept = await save({id, name: "Mock NAS", protocol: "webdav", url: davBase, root: "Movies", username: "alice"});
    assert.equal(kept.has_password, true);
    assert.equal(kept.created_at, created.created_at);
    assert.equal((await external({action: "page", id})).entries.length, 4);
    // 空字符串清除密码 → 模拟服务器返回 401 → 可读中文错误且不回显密码。
    const cleared = await save({id, name: "Mock NAS", protocol: "webdav", url: davBase, root: "Movies", username: "alice", password: ""});
    assert.equal(cleared.has_password, false);
    await rejected({action: "page", id}, /认证失败/);
    // 新密码错误时的错误也不能包含密码本身。
    await save({id, name: "Mock NAS", protocol: "webdav", url: davBase, root: "Movies", username: "alice", password: "very-wrong-secret"});
    await assert.rejects(external({action: "page", id}), error => {
      assert.match(error.message, /认证失败/);
      assert.ok(!error.message.includes("very-wrong-secret"));
      return true;
    });
    // 正确的密码恢复访问。
    const restored = await save({id, name: "Mock NAS", protocol: "webdav", url: davBase, root: "Movies", username: "alice", password: "s3cret"});
    assert.equal(restored.has_password, true);
    assert.equal(restored.username, "alice");
    assert.equal(restored.root, "Movies");
    assert.equal((await external({action: "read", id, path: "A.mp4"})).bytes, 4);
  }
  mock.requireAuth = false;

  // ---------- 更新其它字段 ----------
  {
    const renamed = await save({id, name: "NAS 改名", protocol: "webdav", url: davBase, root: "Movies", username: "bob"});
    assert.equal(renamed.name, "NAS 改名");
    assert.equal(renamed.username, "bob");
    assert.equal(renamed.root, "Movies", "omitted root keeps the previous value");
    assert.equal(renamed.has_password, true, "omitted password keeps the previous value");
    assert.equal(renamed.created_at, created.created_at);
    assert.ok(renamed.updated_at >= created.updated_at);
    assert.equal((await external({action: "stat", id, path: "Movie One.mkv"})).version, '"m1"');
  }

  // ---------- SMB 配置（仅保存与校验，不做真实连接） ----------
  {
    const smb = await save({name: "客厅 SMB", protocol: "smb", url: "\\\\nas.local\\Media\\", username: "guest", root: "tv"});
    assert.equal(smb.url, "smb://nas.local/Media");
    assert.equal(smb.root, "tv");
    assert.equal(smb.has_password, false);
    assert.equal(smb.username, "guest");
    const withPort = await save({name: "端口 SMB", protocol: "smb", url: "smb://nas.local:1445/Media/"});
    assert.equal(withPort.url, "smb://nas.local:1445/Media");
    // 没有真实 SMB 服务器：得到中文错误而不是崩溃或泄露凭据。
    await rejected({action: "page", id: smb.id}, /SMB/);
    assert.deepEqual(await external({action: "delete_source", id: smb.id}), {deleted: true});
    assert.deepEqual(await external({action: "delete_source", id: withPort.id}), {deleted: true});
  }

  // ---------- 16 个片库上限 ----------
  {
    const ids = [];
    // 已有 1 个主片库，因此再创建 15 个即达到上限。
    for (let i = 0; i < 15; i++) {
      ids.push((await save({name: `Extra ${i}`, protocol: "webdav", url: `http://127.0.0.1:${1 + i}/dav`})).id);
    }
    assert.ok(new Set(ids).size === 15, "source ids are random and unique");
    await rejected({action: "save_source", name: "Overflow", protocol: "webdav", url: "http://127.0.0.1:99/dav"}, /16/);
    for (const extra of ids.slice(0, 2)) await external({action: "delete_source", id: extra});
    const replacement = await save({name: "Replacement", protocol: "webdav", url: "http://127.0.0.1:98/dav"});
    assert.ok(!ids.includes(replacement.id));
    for (const extra of ids.slice(2)) await external({action: "delete_source", id: extra});
    await external({action: "delete_source", id: replacement.id});
  }
  {
    const remaining = await external({action: "list_sources"});
    assert.equal(remaining.sources.length, 1);
    assert.equal(remaining.sources[0].id, id);
  }

  // ---------- 删除 ----------
  assert.deepEqual(await external({action: "delete_source", id}), {deleted: true});
  await rejected({action: "delete_source", id}, /不存在/);
  await rejected({action: "page", id}, /外部片库不存在/);
  await rejected({action: "stat", id, path: "A.mp4"}, /外部片库不存在/);
  await rejected({action: "read", id, path: "A.mp4"}, /外部片库不存在/);
  assert.deepEqual(await external({action: "list_sources"}), {sources: []});

  console.log("PASS: external sources save/list/update/delete, WebDAV page cursor/href styles/read Range/200 fallback/stat/auth, password keep/clear/replace, credential redaction, SMB URL normalization, validation and the 16-source limit");
} finally {
  if (child && child.exitCode === null) {
    const stopped = once(child, "exit");
    child.kill();
    await stopped;
  }
  await new Promise(resolve => dav.close(resolve));
  await rm(dir, {recursive: true, force: true});
}
