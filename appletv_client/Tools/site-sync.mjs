#!/usr/bin/env node
// Syncs missing posters and genres for new movies from the configured poster
// site into the hidden cache folder on the Xingxun server. Credentials live in
// a local config file and are never committed or logged.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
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
        if (dot > 0 && VIDEO_EXTENSIONS.has(entry.name.slice(dot + 1).toLowerCase())) output.push(itemPath);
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

  const videos = await collectVideos(rootFolder, []);
  const newVideos = videos.filter((video) => !metadata.movies[video]);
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
      try {
        const info = parseInfo(video);
        let row = null;
        for (const query of info.queries) {
          const rows = await searchRows(page, query);
          row = chooseRow(rows, info);
          if (row) break;
        }
        if (!row) {
          log("no match", video, "query", JSON.stringify(info.queries));
          continue;
        }
        const genres = parseGenres(row.meta);
        if (!genres.length) {
          log("matched without genres", video, row.title);
          continue;
        }
        metadata.movies[video] = { genres };
        changed = true;
        log("classified", video, "=>", row.title, JSON.stringify(genres));

        const posterName = crypto.createHash("sha256").update(video, "utf8").digest("hex") + ".jpg";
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
        log("error classifying", video, error.message);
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
} catch (error) {
  console.error(new Date().toISOString(), "site sync failed:", error.message);
  process.exitCode = 1;
} finally {
  if (browser) await browser.close().catch(() => {});
  releaseLock();
}
