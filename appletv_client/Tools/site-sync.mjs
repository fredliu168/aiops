#!/usr/bin/env node
// Syncs missing posters and genres for new movies from the configured poster
// site into the hidden cache folder on the Xingxun server. Credentials live in
// a local config file and are never committed or logged.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import https from "node:https";
import zlib from "node:zlib";
import { lookup as systemLookup } from "node:dns/promises";
import { fileURLToPath, pathToFileURL } from "node:url";
import { chromium } from "playwright-core";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
const after = (flag) => {
  const index = args.indexOf(flag);
  return index >= 0 ? args[index + 1] : undefined;
};
const configPath = after("--config") || process.env.XINGXUN_SITE_SYNC_CONFIG
  || path.join(os.homedir(), "Library/Application Support/Xingxun/site-sync.json");
const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
const siteBase = String(config.siteBase || "https://www.xn--dpqv20e8ug6r8a.com").replace(/\/+$/, "");
const serverBase = String(config.serverBase || "").replace(/\/+$/, "");
if (!serverBase) throw new Error("serverBase is required in the sync config");
const rootFolder = String(config.rootFolder ?? "").replace(/^\/+|\/+$/g, "");
const metadataPath = String(config.metadataPath || ".xingxun/metadata.json").replace(/^\/+/, "");
const posterDir = String(config.posterDir || ".xingxun/posters").replace(/^\/+|\/+$/g, "");
const subtitleBase = String(config.subtitleBase || "https://api.thesubtitledb.org").replace(/\/+$/, "");
const subtitleDir = String(config.subtitleDir || ".xingxun/subtitles").replace(/^\/+|\/+$/g, "");
const subtitleStatePath = String(config.subtitleStatePath || ".xingxun/subtitle-state.json").replace(/^\/+/, "");
const chrome = config.chrome || "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const lockPath = config.lockPath || path.join(os.homedir(), "Library/Caches/Xingxun/site-sync.lock");
const log = (...parts) => console.log(new Date().toISOString(), ...parts);

const VIDEO_EXTENSIONS = new Set(["mp4", "m4v", "mov", "mkv"]);
const COUNTRIES = new Set(`美国 英国 日本 台湾 大陆 香港 加拿大 中国大陆 中国 内地 韩国 法国 德国 西班牙
  意大利 澳大利亚 新西兰 印度 泰国 俄罗斯 苏联 比利时 荷兰 瑞典 挪威 丹麦 芬兰 冰岛 爱尔兰 瑞士 奥地利 波兰
  捷克 捷克斯洛伐克 匈牙利 罗马尼亚 保加利亚 希腊 土耳其 以色列 伊朗 伊拉克 沙特阿拉伯 阿联酋 卡塔尔 科威特
  埃及 南非 尼日利亚 肯尼亚 摩洛哥 突尼斯 阿尔及利亚 墨西哥 巴西 阿根廷 智利 哥伦比亚 秘鲁 委内瑞拉 乌拉圭
  巴拉圭 玻利维亚 厄瓜多尔 古巴 波多黎各 巴拿马 哥斯达黎加 新加坡 马来西亚 菲律宾 印度尼西亚 印尼 越南 柬埔寨
  老挝 缅甸 尼泊尔 斯里兰卡 孟加拉国 巴基斯坦 阿富汗 哈萨克斯坦 乌克兰 白俄罗斯 立陶宛 拉脱维亚 爱沙尼亚
  格鲁吉亚 亚美尼亚 阿塞拜疆 塞尔维亚 克罗地亚 斯洛文尼亚 斯洛伐克 波黑 黑山 马其顿 阿尔巴尼亚 摩纳哥 卢森堡
  马耳他 塞浦路斯 澳门 西德 东德 南斯拉夫`.split(/\s+/).filter(Boolean));

function acquireLock() {
  fs.mkdirSync(path.dirname(lockPath), { recursive: true });
  try {
    fs.writeFileSync(lockPath, String(process.pid), { flag: "wx" });
    return true;
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  }
  const pid = Number(fs.readFileSync(lockPath, "utf8").trim());
  let alive = false;
  if (pid) {
    try { process.kill(pid, 0); alive = true; } catch {}
  }
  if (alive) return false;
  fs.unlinkSync(lockPath);
  fs.writeFileSync(lockPath, String(process.pid), { flag: "wx" });
  return true;
}

function releaseLock() {
  try {
    if (fs.readFileSync(lockPath, "utf8").trim() === String(process.pid)) fs.unlinkSync(lockPath);
  } catch {}
}

function cleanTitle(text) {
  return String(text)
    .replace(/\[[^\]]*\]/g, " ")
    .replace(/【[^】]*】/g, " ")
    .replace(/[._]+/g, " ")
    .replace(/\s+/g, " ")
    .replace(/^[\s\-–—:：,，]+|[\s\-–—:：,，(（]+$/g, "")
    .trim();
}

function parseInfo(videoPath) {
  const file = videoPath.split("/").pop();
  const stem = file.replace(/\.[^.]+$/, "");
  let titleSource = stem;
  let isSeries = false;
  let season = null;
  let episode = null;
  for (const pattern of [
    /(?:^|[\s._-])S(\d{1,2})[\s._-]?E(\d{1,3})(?=[^\d]|$)/i,
    /(?:^|[\s._-])(\d{1,2})x(\d{1,3})(?=[^\d]|$)/i,
  ]) {
    const match = pattern.exec(stem);
    if (match) {
      isSeries = true;
      season = Number(match[1]);
      episode = Number(match[2]);
      titleSource = stem.slice(0, match.index);
      break;
    }
  }
  const years = [];
  const yearPattern = /(?:^|[^\d])((?:19|20)\d{2})(?=[^\d]|$)/g;
  let match;
  while ((match = yearPattern.exec(titleSource))) {
    years.push({ year: Number(match[1]), index: match.index + match[0].length - 4 });
  }
  const last = years[years.length - 1];
  const year = last ? last.year : null;
  let title = cleanTitle(last ? titleSource.slice(0, last.index) : titleSource);
  if (!title) title = cleanTitle(stem);
  const queries = [];
  if (title) queries.push(title);
  const full = cleanTitle(stem);
  if (full && !queries.includes(full)) queries.push(full);
  return { title, year, isSeries, season, episode, queries };
}

function normalize(text) {
  return String(text || "").toLowerCase().normalize("NFKC").replace(/[^\p{L}\p{N}]+/gu, " ").trim();
}

function rowKind(href) {
  const match = /^\/(mv|tv|ac)\//.exec(href || "");
  return match ? match[1] : null;
}

function rowYear(title) {
  const match = /\((\d{4})\)\s*$/.exec(title || "");
  return match ? Number(match[1]) : null;
}

function chineseNumber(text) {
  if (/^\d+$/.test(text)) return Number(text);
  const digits = { 零: 0, 一: 1, 二: 2, 两: 2, 三: 3, 四: 4, 五: 5, 六: 6, 七: 7, 八: 8, 九: 9 };
  if (!/[十百]/.test(text)) return digits[text] ?? null;
  let total = 0;
  let current = 0;
  for (const character of text) {
    if (character === "十") { total += (current || 1) * 10; current = 0; }
    else if (character === "百") { total += (current || 1) * 100; current = 0; }
    else if (character in digits) current = digits[character];
    else return null;
  }
  return total + current;
}

function parseSeason(title) {
  const text = String(title || "");
  let match = /(?:Season|\bS)\s*(\d{1,2})(?!\d)/i.exec(text);
  if (match) return Number(match[1]);
  match = /第\s*([一二两三四五六七八九十百\d]+)\s*季/.exec(text);
  return match ? chineseNumber(match[1]) : null;
}

function chooseRow(rows, info) {
  const wanted = info.isSeries ? ["tv", "ac"] : ["mv"];
  const query = normalize(info.title);
  const tokens = new Set(query.split(" ").filter(Boolean));
  const candidates = [];
  rows.forEach((row, index) => {
    const kind = rowKind(row.href);
    if (!wanted.includes(kind)) return;
    const foundYear = rowYear(row.title);
    if (info.year && foundYear && Math.abs(info.year - foundYear) > 1) return;
    const foundSeason = parseSeason(row.title);
    if (info.isSeries && info.season && foundSeason !== null && foundSeason !== info.season) return;
    const haystack = normalize(row.title);
    let overlap = 0;
    for (const token of tokens) if (haystack.includes(token)) overlap += 1;
    if (!overlap) return;
    const score = overlap * 5 + (info.year && foundYear === info.year ? 5 : 0) + (foundYear ? 1 : 0)
      + (info.isSeries && info.season && foundSeason === info.season ? 20 : 0);
    candidates.push({ row, score, index });
  });
  candidates.sort((a, b) => b.score - a.score || a.index - b.index);
  return candidates[0]?.row || null;
}

function parseGenres(meta) {
  const tokens = String(meta || "").split("/").map((part) => part.trim()).filter(Boolean);
  const genres = [];
  const type = tokens.shift();
  if (type === "电影") genres.push("电影");
  else if (type === "剧集") genres.push("电视剧");
  else if (type === "动漫") genres.push("动漫");
  for (const token of tokens) {
    if (/^\d+\s*(集|季)$/.test(token) || COUNTRIES.has(token)) continue;
    if (!genres.includes(token)) genres.push(token);
  }
  return genres;
}

function displayTitle(row, info) {
  let title = String(row.title || "").replace(/\s*\(\d{4}\)\s*$/, "").replace(/\s+/g, " ").trim();
  if (info.isSeries && info.season && info.episode && !/S\d{1,2}E\d{1,3}/i.test(title)) {
    title += ` S${String(info.season).padStart(2, "0")}E${String(info.episode).padStart(2, "0")}`;
  }
  return title;
}

async function gotoWithRetry(page, url) {
  let last;
  for (let attempt = 0; attempt < 6; attempt += 1) {
    try {
      await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30000 });
      return;
    } catch (error) {
      last = error;
      await page.waitForTimeout(1500 + attempt * 500);
    }
  }
  throw last;
}

async function login(page) {
  log("logging in to poster site");
  await gotoWithRetry(page, `${siteBase}/user/login`);
  await page.locator("input[name=username]").waitFor({ state: "visible", timeout: 30000 });
  await page.locator("input[name=username]").fill(String(config.username || ""));
  await page.locator("input[name=password]").fill(String(config.password || ""));
  await page.locator("button[type=submit]").click();
  await page.waitForTimeout(4000);
  await page.locator('a[href="/user/logout"]').waitFor({ state: "visible", timeout: 20000 }).catch(() => {});
  if (await page.locator('a[href="/user/logout"]').count() === 0) {
    const text = await page.locator("body").innerText().catch(() => "");
    throw new Error(`poster site login failed: ${text.replace(/\s+/g, " ").slice(0, 200)}`);
  }
  log("logged in");
}

async function searchRows(page, query) {
  const url = `${siteBase}/search?q=${encodeURIComponent(query)}&type=&mode=1`;
  await gotoWithRetry(page, url);
  await page.locator(".sr_lists > div").first().waitFor({ state: "attached", timeout: 8000 }).catch(() => {});
  await page.waitForTimeout(1500);
  return page.locator(".sr_lists > div").evaluateAll((divs) => divs.map((div) => {
    const link = div.querySelector("a.d16");
    if (!link) return null;
    const paragraphs = Array.from(div.querySelectorAll(".text p")).map((p) => p.textContent.trim());
    return {
      href: link.getAttribute("href") || "",
      title: link.textContent.trim(),
      meta: paragraphs[0] || "",
    };
  }).filter(Boolean));
}

async function fetchPoster(row) {
  const match = /^\/(mv|tv|ac)\/([^/?#]+)/.exec(row.href || "");
  if (!match) return null;
  for (const extension of ["avif", "webp"]) {
    const url = `https://img.1234cdn.com/img/${match[1]}/${match[2]}/384.${extension}`;
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(15000) });
      if (!response.ok) continue;
      return Buffer.from(await response.arrayBuffer());
    } catch {}
  }
  return null;
}

async function toJpeg(page, bytes) {
  return Buffer.from(await page.evaluate(async (encoded) => {
    const binary = atob(encoded);
    const data = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) data[i] = binary.charCodeAt(i);
    const bitmap = await createImageBitmap(new Blob([data]));
    const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
    canvas.getContext("2d").drawImage(bitmap, 0, 0);
    const blob = await canvas.convertToBlob({ type: "image/jpeg", quality: 0.88 });
    const output = new Uint8Array(await blob.arrayBuffer());
    let text = "";
    for (let i = 0; i < output.length; i += 0x8000) {
      text += String.fromCharCode(...output.subarray(i, i + 0x8000));
    }
    return btoa(text);
  }, bytes.toString("base64")), "base64");
}

const resolvedHosts = new Map();

async function resolveHost(hostname) {
  if (/^\d+\.\d+\.\d+\.\d+$/.test(hostname)) return hostname;
  if (resolvedHosts.has(hostname)) return resolvedHosts.get(hostname);
  let address;
  try {
    const query = `https://dns.alidns.com/resolve?name=${encodeURIComponent(hostname)}&type=A`;
    const data = await new Promise((resolve, reject) => {
      const request = https.get(query, {
        headers: { accept: "application/dns-json", "User-Agent": "XingxunTV/1.0" },
        timeout: 10000,
      }, (response) => {
        if (response.statusCode !== 200) {
          response.resume();
          reject(new Error(`DNS HTTP ${response.statusCode}`));
          return;
        }
        let body = "";
        response.setEncoding("utf8");
        response.on("data", (chunk) => { body += chunk; });
        response.on("end", () => {
          try { resolve(JSON.parse(body)); } catch (error) { reject(error); }
        });
      });
      request.on("timeout", () => request.destroy(new Error("DNS timeout")));
      request.on("error", reject);
    });
    address = (data.Answer || [])
      .filter((answer) => answer.type === 1 && /^\d+\.\d+\.\d+\.\d+$/.test(answer.data || ""))[0]?.data;
  } catch {}
  if (!address) {
    try { address = (await systemLookup(hostname, { family: 4 })).address; } catch {}
  }
  if (!address) throw new Error(`DNS lookup failed for ${hostname}`);
  resolvedHosts.set(hostname, address);
  return address;
}

async function httpsGet(target, headers = {}, limit = 4 * 1024 * 1024) {
  let current = new URL(target);
  for (let redirect = 0; redirect < 6; redirect += 1) {
    if (current.protocol !== "https:") throw new Error("only https subtitle requests are allowed");
    const address = await resolveHost(current.hostname);
    const response = await new Promise((resolve, reject) => {
      const request = https.request({
        hostname: current.hostname,
        port: current.port || 443,
        path: current.pathname + current.search,
        method: "GET",
        headers: { "User-Agent": "XingxunTV/1.0", ...headers },
        lookup: (_hostname, options, callback) => {
          if (options?.all) callback(null, [{ address, family: 4 }]);
          else callback(null, address, 4);
        },
        timeout: 20000,
      }, (res) => {
        const chunks = [];
        let size = 0;
        res.on("data", (chunk) => {
          size += chunk.length;
          if (size > limit) {
            res.destroy(new Error("response too large"));
            return;
          }
          chunks.push(chunk);
        });
        res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
        res.on("error", reject);
      });
      request.on("timeout", () => request.destroy(new Error("request timeout")));
      request.on("error", reject);
      request.end();
    });
    if ([301, 302, 303, 307, 308].includes(response.status)) {
      const location = response.headers.location;
      if (!location) throw new Error(`redirect without Location (${response.status})`);
      current = new URL(location, current);
      continue;
    }
    let body = response.body;
    const encoding = String(response.headers["content-encoding"] || "").toLowerCase();
    if (encoding === "gzip") body = zlib.gunzipSync(body);
    else if (encoding === "deflate") body = zlib.inflateSync(body);
    else if (encoding === "br") body = zlib.brotliDecompressSync(body);
    return { status: response.status, headers: response.headers, body };
  }
  throw new Error("too many subtitle redirects");
}

function subtitleCacheName(video) {
  const revision = `${video.path}\n${video.bytes}\n${video.modified}`;
  return crypto.createHash("sha256").update(revision, "utf8").digest("hex") + ".vtt";
}

function subtitleKeywords(videoPath) {
  const stem = videoPath.split("/").pop().replace(/\.[^.]+$/, "");
  const tokens = new Set();
  let current = "";
  for (const character of stem.toLowerCase()) {
    if (/[\p{L}\p{N}]/u.test(character)) current += character;
    else if (current) {
      if (current.length >= 2) tokens.add(current);
      current = "";
    }
  }
  if (current.length >= 2) tokens.add(current);
  return tokens;
}

function allowedSubtitleURL(raw) {
  try {
    const url = new URL(raw);
    return url.protocol === "https:"
      && (url.hostname === "thesubtitledb.org" || url.hostname.endsWith(".thesubtitledb.org"));
  } catch {
    return false;
  }
}

const TITLE_STOP_WORDS = new Set([
  "the", "a", "an", "of", "and", "or", "in", "on", "to", "you", "i", "my", "your",
  "is", "for", "with", "at", "by", "from", "this", "that", "are", "it",
]);

function compactTitle(text) {
  return String(text || "").toLowerCase().replace(/[^\p{L}\p{N}]/gu, "");
}

function titleTokens(text) {
  return new Set((String(text || "").toLowerCase().match(/[\p{L}\p{N}]{2,}/gu) || [])
    .filter((token) => !TITLE_STOP_WORDS.has(token)));
}

function subtitleTitleMatches(name, info, video, entry) {
  const candidateCompact = compactTitle(name);
  if (candidateCompact.length < 2) return false;
  const candidateTokens = titleTokens(name);
  const names = [
    info.title,
    entry?.title || "",
    video.path.split("/").pop().replace(/\.[^.]+$/, ""),
  ].filter(Boolean);
  for (const known of names) {
    const knownCompact = compactTitle(known);
    if (knownCompact.length >= 2
        && (knownCompact.includes(candidateCompact) || candidateCompact.includes(knownCompact))) return true;
    const knownTokens = titleTokens(known);
    if (knownTokens.size && candidateTokens.size) {
      let overlap = 0;
      for (const token of knownTokens) if (candidateTokens.has(token)) overlap += 1;
      if (overlap >= Math.min(2, knownTokens.size)) return true;
    }
  }
  return false;
}

function subtitleQueryURLs(info, video, entry) {
  const drill = info.isSeries && info.season && info.episode
    ? `/season/${info.season}/episode/${info.episode}` : "";
  const tiers = [];
  if (entry?.imdb && /^tt\d{6,9}$/.test(entry.imdb)) {
    tiers.push([`/v1/by-imdb/${entry.imdb}${drill}`, {}]);
  }
  const release = video.path.split("/").pop().replace(/\.[^.]+$/, "");
  if (release) tiers.push([`/v1/by-releasename${drill}`, { release }]);
  if (info.title) tiers.push([`/v1/by-title${drill}`, { q: info.title }]);
  if (!info.isSeries && entry?.title && entry.title !== info.title) {
    tiers.push([`/v1/by-title${drill}`, { q: entry.title }]);
  }
  const urls = [];
  for (const language of ["zh", "ze", "zt", "en"]) {
    for (const [route, params] of tiers) {
      const url = new URL(subtitleBase + route);
      url.searchParams.set("lang", language);
      url.searchParams.set("limit", "20");
      url.searchParams.set("client", "XingxunTV");
      for (const [key, value] of Object.entries(params)) url.searchParams.set(key, value);
      urls.push(url.toString());
    }
  }
  return urls;
}

function selectSubtitle(lookup, info, video, entry) {
  if (!lookup?.title?.name) return null;
  if (!subtitleTitleMatches(lookup.title.name, info, video, entry)) return null;
  const expected = info.isSeries ? "tv" : "movie";
  const mediaType = String(lookup.title.media_type || "").toLowerCase();
  if (mediaType && mediaType !== expected) return null;
  if (!info.isSeries && info.year && lookup.title.year
      && Math.abs(info.year - lookup.title.year) > 1) return null;
  const formats = new Set(["srt", "ass", "ssa", "vtt"]);
  const tokens = subtitleKeywords(video.path);
  const ranked = [];
  for (const item of lookup.subtitles?.items || []) {
    const format = String(item.format || "").toLowerCase();
    if (!formats.has(format) || !allowedSubtitleURL(item.download_url)) continue;
    const language = String(item.language || "").toLowerCase();
    const languageRank = { zh: 0, ze: 1, zt: 2, zc: 3, en: 4 }[language] ?? 50;
    const release = String(item.release_name || "").toLowerCase();
    let overlap = 0;
    for (const token of tokens) if (release.includes(token)) overlap += 1;
    ranked.push({
      item,
      languageRank,
      hearingImpaired: item.hearing_impaired ? 1 : 0,
      overlap,
      bytes: Number(item.bytes) || 0,
    });
  }
  ranked.sort((a, b) => a.languageRank - b.languageRank || a.hearingImpaired - b.hearingImpaired
    || b.overlap - a.overlap || b.bytes - a.bytes);
  return ranked[0]?.item || null;
}

function vttTime(seconds) {
  const total = Math.max(0, Math.round(seconds * 1000));
  const hours = Math.floor(total / 3_600_000);
  const minutes = Math.floor(total / 60_000) % 60;
  const secs = Math.floor(total / 1000) % 60;
  const millis = total % 1000;
  return [hours, minutes, secs].map((value) => String(value).padStart(2, "0")).join(":")
    + "." + String(millis).padStart(3, "0");
}

function parseSubtitleTime(text) {
  const parts = String(text).trim().replace(",", ".").split(":").map(Number);
  if (parts.some((value) => !Number.isFinite(value)) || (parts.length !== 2 && parts.length !== 3)) return null;
  return parts.length === 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : parts[0] * 60 + parts[1];
}

function cleanSubtitleText(text) {
  return String(text)
    .replace(/\{[^}]*\}/g, "")
    .replace(/\\N/g, "\n").replace(/\\n/g, "\n").replace(/\\h/g, " ")
    .replace(/<[^>]+>/g, "")
    .replace(/&nbsp;/g, " ").replace(/&lt;/g, "<").replace(/&gt;/g, ">")
    .replace(/&quot;/g, "\"").replace(/&#39;/g, "'").replace(/&amp;/g, "&")
    .split("\n").map((line) => line.trim()).join("\n").trim();
}

function toWebVTT(raw, format) {
  let text = String(raw).replace(/^\uFEFF/, "").replace(/\r\n?/g, "\n");
  if (format === "vtt" || /^WEBVTT/.test(text.trimStart())) {
    return /^WEBVTT/.test(text.trimStart()) ? text : "WEBVTT\n\n" + text;
  }
  if (format === "srt") {
    return "WEBVTT\n\n" + text.replace(/(\d{2}:\d{2}:\d{2}),(\d{3})/g, "$1.$2");
  }
  if (format === "ass" || format === "ssa") {
    let fields = [];
    let inEvents = false;
    const cues = [];
    for (const rawLine of text.split("\n")) {
      const line = rawLine.trim();
      if (line.startsWith("[") && line.endsWith("]")) {
        inEvents = line.toLowerCase() === "[events]";
        continue;
      }
      if (!inEvents) continue;
      if (line.toLowerCase().startsWith("format:")) {
        fields = line.slice(7).split(",").map((field) => field.trim().toLowerCase());
        continue;
      }
      if (!line.toLowerCase().startsWith("dialogue:")) continue;
      if (!fields.length) fields = ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"];
      const body = line.slice(9).trim();
      const parts = body.split(",");
      if (parts.length < fields.length) continue;
      const rest = parts.splice(fields.length - 1).join(",");
      parts.push(rest);
      const startIndex = fields.indexOf("start");
      const endIndex = fields.indexOf("end");
      const textIndex = fields.indexOf("text");
      if (startIndex < 0 || endIndex < 0 || textIndex < 0) continue;
      const start = parseSubtitleTime(parts[startIndex]);
      const end = parseSubtitleTime(parts[endIndex]);
      const cueText = cleanSubtitleText(parts[textIndex]);
      if (start === null || end === null || end <= start || !cueText) continue;
      cues.push({ start, end, text: cueText });
    }
    cues.sort((a, b) => a.start - b.start);
    return "WEBVTT\n\n" + cues.map((cue) =>
      `${vttTime(cue.start)} --> ${vttTime(cue.end)}\n${cue.text}\n`).join("\n");
  }
  return "WEBVTT\n\n" + text;
}

const locked = acquireLock();
if (!locked) {
  log("another site sync is already running");
  process.exit(0);
}

let browser;
try {
  const { call, importSecret } = await import(
    pathToFileURL(path.resolve(scriptDir, "../../web/app.js")).href
  );
  const key = await importSecret(fs.readFileSync(config.keyFile, "utf8").trim());
  const api = (operation) => call(key, operation, serverBase);

  const readServerFile = async (target) => {
    try {
      const reply = await api({ op: "read", path: target });
      return Buffer.from(reply.data, "base64");
    } catch (error) {
      if (/no such file|not found|不存在/i.test(error.message)) return null;
      throw error;
    }
  };
  const saveServerFile = async (target, bytes) => {
    const existing = await readServerFile(target);
    const original = existing ? crypto.createHash("sha256").update(existing).digest("hex") : "";
    await api({
      op: "save",
      path: target,
      original,
      data: bytes.toString("base64"),
      create: !existing,
    });
  };
  const ensureFolder = async (folder) => {
    let current = "";
    for (const part of String(folder).split("/").filter(Boolean)) {
      current = current ? `${current}/${part}` : part;
      try { await api({ op: "mkdir", path: current }); } catch (error) {
        if (!/exist|已存在/i.test(error.message)) log("mkdir", current, error.message);
      }
    }
  };
  const listFolder = async (folder) => {
    const entries = [];
    const seen = new Set();
    let cursor = null;
    for (let pageNumber = 0; pageNumber < 100; pageNumber += 1) {
      const page = await api({ op: "page", path: folder || ".", hide_hidden: true, after: cursor });
      entries.push(...page.entries);
      if (!page.next || seen.has(page.next)) break;
      seen.add(page.next);
      cursor = page.next;
    }
    return entries;
  };
  const collectVideos = async (folder, output = [], depth = 0) => {
    if (output.length >= 5000) return output;
    const entries = await listFolder(folder);
    for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
      const itemPath = folder ? `${folder}/${entry.name}` : entry.name;
      if (entry.kind === "dir") {
        if (depth < 8) await collectVideos(itemPath, output, depth + 1);
      } else if (entry.kind === "file") {
        const dot = entry.name.lastIndexOf(".");
        if (dot > 0 && VIDEO_EXTENSIONS.has(entry.name.slice(dot + 1).toLowerCase())) {
          output.push({
            path: itemPath,
            bytes: Number(entry.bytes) || 0,
            modified: Number(entry.modified) || 0,
          });
        }
      }
      if (output.length >= 5000) break;
    }
    return output;
  };

  const metadataBytes = await readServerFile(metadataPath);
  let metadata = { version: 1, movies: {} };
  if (metadataBytes) {
    try {
      const parsed = JSON.parse(metadataBytes.toString("utf8"));
      metadata = { ...parsed, movies: parsed?.movies && typeof parsed.movies === "object" ? parsed.movies : {} };
      if (!metadata.version) metadata.version = 1;
    } catch {
      log("metadata is not valid JSON; refusing to overwrite it");
      process.exitCode = 1;
      throw new Error("invalid metadata");
    }
  }

  const syncSubtitles = async () => {
    if (!videos.length) return;
    await ensureFolder(subtitleDir);
    const names = new Set();
    try {
      for (const entry of await api({ op: "list", path: subtitleDir })) names.add(entry.name);
    } catch {}
    const stateBytes = await readServerFile(subtitleStatePath);
    let state = {};
    if (stateBytes) {
      try {
        const parsed = JSON.parse(stateBytes.toString("utf8"));
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) state = parsed;
      } catch {}
    }
    let stateChanged = false;
    let cached = 0;
    let missing = 0;
    let skipped = 0;
    const now = Date.now();
    for (const video of videos) {
      const cacheName = subtitleCacheName(video);
      if (names.has(cacheName)) continue;
      if (state[cacheName] && now - Number(state[cacheName]) < 24 * 3600 * 1000) {
        skipped += 1;
        continue;
      }
      const info = parseInfo(video.path);
      const entry = metadata.movies[video.path];
      let candidate = null;
      for (const url of subtitleQueryURLs(info, video, entry)) {
        try {
          const response = await httpsGet(url, { Accept: "application/json" });
          if (response.status !== 200) continue;
          let lookup;
          try { lookup = JSON.parse(response.body.toString("utf8")); } catch { continue; }
          candidate = selectSubtitle(lookup, info, video, entry);
          if (candidate) break;
        } catch (error) {
          log("subtitle lookup error", video.path, error.message);
        }
      }
      if (!candidate) {
        missing += 1;
        state[cacheName] = now;
        stateChanged = true;
        log("no subtitle", video.path);
        continue;
      }
      try {
        const download = new URL(candidate.download_url);
        if (!download.searchParams.has("client")) download.searchParams.set("client", "XingxunTV");
        const response = await httpsGet(download.toString(), { Accept: "*/*" });
        if (response.status !== 200) throw new Error(`HTTP ${response.status}`);
        const text = response.body.toString("utf8");
        const head = text.trimStart().slice(0, 20).toLowerCase();
        if (!head || head.startsWith("<!doctype html") || head.startsWith("<html")) {
          throw new Error("download was not a subtitle");
        }
        const format = String(candidate.format || "").toLowerCase();
        const bytes = Buffer.from(toWebVTT(text, format), "utf8");
        if (!bytes.length || bytes.length > 3 * 1024 * 1024) throw new Error("subtitle size invalid");
        try {
          await api({
            op: "upload",
            path: `${subtitleDir}/${cacheName}`,
            data: bytes.toString("base64"),
          });
        } catch (error) {
          if (!/exist|已存在/i.test(error.message)) throw error;
        }
        names.add(cacheName);
        cached += 1;
        if (state[cacheName]) {
          delete state[cacheName];
          stateChanged = true;
        }
        log("subtitle cached", video.path, candidate.language || "", format);
      } catch (error) {
        missing += 1;
        state[cacheName] = now;
        stateChanged = true;
        log("subtitle download error", video.path, error.message);
      }
    }
    if (stateChanged) {
      await ensureFolder(path.dirname(subtitleStatePath));
      await saveServerFile(subtitleStatePath, Buffer.from(JSON.stringify(state, null, 1)));
    }
    log(`subtitles: ${cached} cached, ${missing} missing, ${skipped} postponed`);
  };

  const videos = await collectVideos(rootFolder, []);
  const newVideos = videos.filter((video) => !metadata.movies[video.path]);
  log(`library ${videos.length} videos, ${newVideos.length} new`);
  if (!newVideos.length) {
    log("nothing to classify");
  } else {
    await ensureFolder(path.dirname(metadataPath));
    await ensureFolder(posterDir);
    const posterNames = new Set();
    try {
      for (const entry of await api({ op: "list", path: posterDir })) posterNames.add(entry.name);
    } catch {}

    browser = await chromium.launch({ headless: true, executablePath: chrome });
    const context = await browser.newContext({ viewport: { width: 1320, height: 900 } });
    const page = await context.newPage();
    await login(page);

    let changed = false;
    for (const video of newVideos) {
      const videoPath = video.path;
      try {
        const info = parseInfo(videoPath);
        let row = null;
        for (const query of info.queries) {
          const rows = await searchRows(page, query);
          row = chooseRow(rows, info);
          if (row) break;
        }
        if (!row) {
          log("no match", videoPath, "query", JSON.stringify(info.queries));
          continue;
        }
        const title = displayTitle(row, info);
        const genres = parseGenres(row.meta);
        if (!genres.length && !title) {
          log("matched without title or genres", videoPath, row.title);
          continue;
        }
        let imdb = null;
        let overview = null;
        try {
          await gotoWithRetry(page, new URL(row.href, siteBase).toString());
          await page.waitForTimeout(800);
          imdb = /tt\d{6,9}/.exec(await page.content())?.[0] || null;
          const summary = await page.locator(".movie-summary .summary").first()
            .innerText({ timeout: 3000 }).catch(() => "");
          overview = summary.replace(/\s+/g, " ").trim() || null;
        } catch (error) {
          log("imdb lookup error", videoPath, error.message);
        }
        metadata.movies[videoPath] = {
          title,
          genres,
          ...(imdb ? { imdb } : {}),
          ...(overview ? { overview } : {}),
        };
        changed = true;
        log("classified", videoPath, "=>", title, JSON.stringify(genres), imdb || "", overview ? `${overview.length} chars` : "no overview");

        const posterName = crypto.createHash("sha256").update(videoPath, "utf8").digest("hex") + ".jpg";
        if (!posterNames.has(posterName)) {
          const source = await fetchPoster(row);
          if (source) {
            const jpeg = await toJpeg(page, source);
            try {
              await api({
                op: "upload",
                path: `${posterDir}/${posterName}`,
                data: jpeg.toString("base64"),
              });
              posterNames.add(posterName);
            } catch (error) {
              if (/exist|已存在/i.test(error.message)) posterNames.add(posterName);
              else throw error;
            }
          }
        }
      } catch (error) {
        log("error classifying", videoPath, error.message);
      }
    }

    if (changed) {
      const bytes = Buffer.from(JSON.stringify(metadata, null, 1));
      if (bytes.length > 1024 * 1024) {
        log("metadata exceeds the app's 1 MiB limit; not written");
        process.exitCode = 1;
      } else {
        await saveServerFile(metadataPath, bytes);
        log(`metadata updated, ${Object.keys(metadata.movies).length} entries`);
      }
    }
  }
  if (browser) {
    await browser.close().catch(() => {});
    browser = undefined;
  }
  await syncSubtitles();
} catch (error) {
  console.error(new Date().toISOString(), "site sync failed:", error.message);
  process.exitCode = 1;
} finally {
  if (browser) await browser.close().catch(() => {});
  releaseLock();
}
