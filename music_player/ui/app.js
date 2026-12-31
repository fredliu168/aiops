"use strict";
const $ = (id) => document.getElementById(id);
const all = (selector) => [...document.querySelectorAll(selector)];
const send = (cmd, args = {}) => window.ipc.postMessage(JSON.stringify({ cmd, ...args }));
const esc = (s) =>
  String(s).replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
  );
const icon = (name) => `<svg aria-hidden="true"><use href="#i-${name}"></use></svg>`;
const clock = (seconds) => {
  const t = Math.max(0, Math.floor(seconds || 0));
  return [Math.floor(t / 60), t % 60].map((n) => String(n).padStart(2, "0")).join(":");
};
const pages = {
  home: ["音乐馆", "music"],
  local: ["本地音乐", "device-desktop"],
  remote: ["AIOps 音乐", "cloud"],
  liked: ["我喜欢", "heart"],
  recent: ["最近播放", "history"],
};
const sources = { demo: "试听", local: "本地", remote: "AIOps" };
const modal = $("modal"),
  popup = $("popup"),
  drawer = $("drawer"),
  turntable = $("turntable"),
  search = $("search");
let lib,
  connected,
  certificateException = false,
  view = "home",
  byId = new Map(),
  visible = [],
  favorites = new Set();
let status = {},
  busySeek = false,
  unmuted = 70,
  toastTimer;
let sortKey = "",
  order = 1,
  trail = ["home"],
  cursor = 0,
  limit = 150;
// Cache only a limited number of decoded artwork URLs, even for a large library.
const covers = new Map();
const requested = new Set();
let folderStatus = {};
let coverRevision;
let refreshingLocal = false;
const logoNames = ["morning", "night"];
all(".feature img").forEach((img, i) =>
  document.documentElement.style.setProperty("--" + logoNames[i], `url(${img.src})`),
);
all("[data-icon]").forEach((el) => (el.innerHTML = icon(el.dataset.icon)));
const toast = (text) => {
  clearTimeout(toastTimer);
  $("toast").textContent = text;
  $("toast").hidden = false;
  toastTimer = setTimeout(() => ($("toast").hidden = true), 3600);
};
function art(t) {
  if (t?.source === "demo") return `<span class="art ${logoNames[t.id - 1]}"></span>`;
  return `<span class="art" ${t ? `data-cover="${t.id}"` : ""}>${icon("disc")}</span>`;
}
function coverButton(t, inList = false) {
  if (!t) return art(t);
  const close = !inList && !turntable.hidden && t.id === lib.queue.current;
  const title = close ? "收起唱机模式" : "打开唱机模式";
  return `<button class="cover-button" data-action="turntable" data-id="${t.id}" title="${title}" aria-label="${title} · ${esc(t.title)}">${art(t)}<span class="expand">${icon(close ? "chevron-left" : "chevron-right")}</span></button>`;
}
// 同一首歌可能同时出现在播放栏、歌单、列表和歌词面板里。
const visibleArt = new Set();
function requestCovers() {
  if (folderStatus.covers?.busy) return;
  const ids = new Set([...visibleArt].map((el) => Number(el.dataset.cover)));
  for (const id of requested) {
    if (!ids.has(id)) {
      requested.delete(id);
      send("cancelCover", { id });
    }
  }
  for (const id of ids) {
    if (!covers.has(id) && !requested.has(id) && byId.has(id)) {
      requested.add(id);
      send("cover", { id });
    }
  }
}
const observer = new IntersectionObserver(
  (entries) => {
    for (const entry of entries) {
      if (entry.isIntersecting && entry.target.isConnected) visibleArt.add(entry.target);
      else visibleArt.delete(entry.target);
    }
    requestCovers();
  },
  { rootMargin: "120px" },
);
function paintCover(el, url) {
  el.style.backgroundImage = `url(${url})`;
  el.textContent = "";
}
function observeArt() {
  observer.disconnect();
  visibleArt.clear();
  let waiting = false;
  all("[data-cover]").forEach((el) => {
    if (el.closest("[inert], [hidden]")) return;
    const id = Number(el.dataset.cover);
    if (covers.get(id)) paintCover(el, covers.get(id));
    else if (!covers.has(id)) {
      waiting = true;
      observer.observe(el);
    }
  });
  if (!waiting) requestCovers();
}
function love(id) {
  const on = favorites.has(id);
  return `<button class="plain love ${on ? "on" : ""}" data-action="favorite" data-id="${id}" title="${on ? "取消喜欢" : "我喜欢"}">${icon(on ? "heart-fill" : "heart")}</button>`;
}
function showPage(name, record = true) {
  if (record && name !== view) {
    trail.splice(++cursor, Infinity, name);
  }
  view = name;
  sortKey = "";
  order = 1;
  search.value = "";
  closeDrawer();
  popup.hidden = true;
  limit = 150;
  render();
  $("main").scrollTop = 0;
}
function libraryRows(page = view, term = search.value) {
  const query = term.toLowerCase().trim();
  if (query)
    return lib.songs.filter((t) =>
      [t.title, t.artist, t.album].some((f) => f.toLowerCase().includes(query)),
    );
  let ids;
  if (page === "liked") ids = lib.favorites;
  else if (page === "recent") ids = lib.recent;
  else if (page.startsWith("list-")) ids = lib.lists[+page.slice(5)]?.ids;
  if (ids) return ids.map((id) => byId.get(id)).filter(Boolean);
  return page === "home" ? [...lib.songs] : lib.songs.filter((t) => t.source === page);
}
function render(commentDatabase) {
  favorites = new Set(lib.favorites);
  byId = new Map(lib.songs.map((t) => [t.id, t]));
  comments.sync(commentDatabase);
  document.documentElement.classList.toggle("dark", lib.dark);
  const portable = pod.render();
  spectrum.refresh(lib.queue.current, portable ? $("portable") : document.querySelector("footer"));
  if (portable) {
    observeArt();
    return;
  }
  $("theme").innerHTML = icon(lib.dark ? "sun" : "moon");
  $("connection").classList.toggle("online", connected);
  $("connection").classList.toggle("certificate-warning", certificateException);
  $("connection").innerHTML = connected
    ? `${icon("circle-fill")}AIOps ${certificateException ? "证书未验证" : "已连接"}`
    : `${icon("cloud")}连接 AIOps`;
  $("connection").title = connected ? lib.server : "连接星巡服务器";
  $("back").disabled = cursor === 0;
  $("forward").disabled = cursor === trail.length - 1;
  $("nav").innerHTML = Object.entries(pages)
    .map(
      ([id, [name, svg]]) =>
        `<button data-action="page" data-page="${id}" class="${view === id ? "active" : ""}">${icon(svg)}${name}</button>`,
    )
    .join("");
  $("lists").innerHTML =
    lib.lists
      .map(
        (list, i) =>
          `<button data-action="page" data-page="list-${i}" class="${view === "list-" + i ? "active" : ""}">${art(byId.get(list.ids[0]))}<span class="label"><b>${esc(list.name)}</b><small>${list.ids.length} 首</small></span></button>`,
      )
      .join("") || `<p>暂无歌单</p>`;
  renderMusic();
  renderTurntable();
  renderFooter();
  if (!drawer.hidden && drawer.dataset.mode !== "comments") renderDrawer();
  observeArt();
}
function renderLocalRefresh() {
  const button = $("refreshLocal");
  if (!button) return;
  const hasSources = lib.local_folders?.length || visible.length;
  button.dataset.action = hasSources ? "refreshLocal" : "folder";
  button.title = hasSources ? "扫描已添加的文件夹和本地歌曲所在目录" : "选择要扫描的本地音乐文件夹";
  button.disabled = refreshingLocal;
  button.classList.toggle("loading", refreshingLocal);
  button.innerHTML = icon("refresh") + (refreshingLocal ? "刷新中" : "刷新");
}
function renderMusic() {
  visible = libraryRows();
  const searching = !!search.value.trim(),
    home = view === "home" && !searching;
  const list = view.startsWith("list-") ? lib.lists[+view.slice(5)] : null;
  const title = searching ? "搜索结果" : pages[view]?.[0] || list?.name || "歌单";
  $("heading").textContent = title;
  $("features").hidden = !home || !lib.songs.some((t) => t.source === "demo");
  all(".feature").forEach((el) => {
    el.hidden = !byId.has(+el.dataset.id);
    el.querySelector("i").innerHTML = icon(
      status.playing && status.id === +el.dataset.id ? "player-pause-fill" : "player-play-fill",
    );
  });
  const addLabel =
    view === "remote" && !searching ? (connected ? "浏览服务器" : "连接 AIOps") : "添加音乐";
  $("toolbar").innerHTML = `<h2>${home ? "全部歌曲" : `<small>${visible.length} 首</small>`}</h2>
  <button class="pill primary" data-action="playAll" ${visible.length ? "" : "disabled"}>${icon("player-play-fill")}播放全部</button>
  ${list && !searching ? '<button class="plain" title="删除歌单" data-action="deleteList">' + icon("trash") + "</button>" : ""}
  <button class="pill end" data-action="${view === "remote" && !searching ? "server" : "add"}">${icon("plus")}${addLabel}</button>
  ${view === "local" && !searching && visible.length ? '<button class="pill" data-action="uploadMusic">上传到 AIOps</button>' : ""}
  ${view === "local" && !searching ? '<button class="pill" id="refreshLocal"></button>' : ""}`;
  renderLocalRefresh();
  if (!visible.length) {
    const hint = searching
      ? "没有匹配的歌曲，试试歌手或专辑名"
      : list
        ? "点击歌曲的更多菜单，将歌曲添加到这个歌单"
        : {
            home: "添加本地文件或 AIOps 音乐",
            local: "拖入音频文件或文件夹，也可以点击「添加音乐」",
            remote: "连接 AIOps 后，选择服务器中的音乐文件夹",
            liked: "点击歌曲旁的爱心，就能在这里找到它",
            recent: "播放过的歌曲会出现在这里",
          }[view];
    $("songs").innerHTML =
      `<div class="empty">${icon(searching ? "search" : pages[view]?.[1] || "playlist")}${hint}</div>`;
    return;
  }
  if (sortKey)
    visible.sort(
      (a, b) =>
        order *
        (sortKey === "duration"
          ? a.duration - b.duration
          : a[sortKey].localeCompare(b[sortKey], "zh-CN", { numeric: true })),
    );
  const head = (key, name) =>
    `<button class="${key}" data-action="sort" data-sort="${key}">${name}${sortKey === key ? `<span style="transform:rotate(${order === 1 ? 0 : 180}deg)">${icon("arrow-up")}</span>` : ""}</button>`;
  $("songs").innerHTML =
    `<div class="row table-head"><span>#</span>${head("title", "歌曲")}<span></span>${head("artist", "歌手")}${head("album", "专辑")}${head("source", "来源")}${head("duration", "时长")}</div>`;
  appendRows(0);
}
function appendRows(from) {
  $("songs").insertAdjacentHTML(
    "beforeend",
    visible
      .slice(from, limit)
      .map((t, i) => {
        const current = t.id === lib.queue.current;
        return `<div class="row song ${current ? "active" : ""}" data-id="${t.id}">
      <button class="index" data-action="play" title="播放"><span class="normal">${current && status.playing ? icon("chart-bar") : i + from + 1}</span><span class="hover">${icon("player-play-fill")}</span></button>
      <div class="track">${coverButton(t, true)}<button class="track-name ell" data-action="play" title="${esc(t.title)}">${esc(t.title)}</button></div>
      ${love(t.id)}
      <span class="ell" title="${esc(t.artist)}">${esc(t.artist)}</span><span class="ell" title="${esc(t.album)}">${esc(t.album)}</span>
      <span class="ell" title="${esc(t.server || "")} ${esc(t.path)}">${sources[t.source]}</span>
      <span class="duration">${t.duration ? clock(t.duration) : "--:--"}</span>
      <button class="plain menu" data-action="more" title="更多">${icon("dots")}</button>
    </div>`;
      })
      .join(""),
  );
}
$("main").onscroll = () => {
  const main = $("main");
  if (limit < visible.length && main.scrollTop + main.clientHeight > main.scrollHeight - 240) {
    limit += 150;
    appendRows(limit - 150);
    observeArt();
  }
  popup.hidden = true;
};
function slider(el, value) {
  el.value = value;
  el.style.setProperty("--pct", `${(100 * el.value) / el.max}%`);
}
function volume(value, post = true) {
  if (post) lib.volume = value / 100;
  slider($("volume"), value);
  $("mute").innerHTML = icon(value ? "volume" : "volume-off");
  $("mute").title = value ? "静音" : "取消静音";
  if (value) unmuted = value;
  if (post) send("volume", { value: value / 100 });
}
function renderFooter() {
  const { current, shuffle, repeat } = lib.queue;
  const t = byId.get(current);
  $("current").innerHTML = t
    ? `${coverButton(t)}<button data-action="lyrics" class="label"><b>${esc(t.title)}</b><small>${esc(t.artist)}</small></button>${love(t.id)}`
    : `${art()}<small>未选择歌曲</small>`;
  $("shuffle").classList.toggle("on", shuffle);
  $("repeat").classList.toggle("on", !!repeat);
  $("repeat").innerHTML = icon(repeat === 2 ? "repeat-once" : "repeat");
  $("repeat").title = ["顺序播放", "列表循环", "单曲循环"][repeat];
  volume(Math.round(lib.volume * 100), false);
}

let recordId, openOnPlay, idleTimer;
const deck = turntable.querySelector(".deck");
const recordLines = $("recordLines");
function wakePlayer() {
  if (turntable.hidden) return;
  document.body.classList.remove("idle");
  clearTimeout(idleTimer);
  idleTimer = setTimeout(() => {
    if (!drawer.hidden || modal.open || busySeek) wakePlayer();
    else document.body.classList.add("idle");
  }, 2800);
}
function setTurntable(open) {
  const visible = !turntable.hidden;
  if (open === visible) return;
  closeDrawer();
  popup.hidden = true;
  turntable.hidden = !open;
  document.body.classList.toggle("listening", open);
  for (const el of all("aside, header, main")) el.inert = open;
  if (open) {
    turntable.querySelector("[data-action=closeTurntable]").focus({ preventScroll: true });
    wakePlayer();
  } else {
    clearTimeout(idleTimer);
    clearTimeout(followTimer);
    followTimer = undefined;
    document.body.classList.remove("idle");
    turntable.classList.remove("playing");
    recordId = undefined;
    turntable.querySelector(".record").replaceChildren();
    recordLines.replaceChildren();
  }
}
function updateDeck() {
  const current = status.id === recordId;
  const playing = current && status.playing && !status.loading;
  const loading = current && status.loading;
  turntable.classList.toggle("playing", playing);
  const angle = status.duration ? Math.min(1, status.position / status.duration) : 0;
  deck.style.setProperty("--arm-angle", `${-8 + 8 * angle}deg`);
  const title = loading ? "取消缓存" : playing ? "暂停" : "播放";
  if (deck.title !== title || !deck.querySelector(".deck-key svg")) {
    deck.title = title;
    const key = deck.querySelector(".deck-key");
    key.classList.toggle("loading", loading);
    key.innerHTML = icon(loading ? "loader-2" : playing ? "player-pause-fill" : "player-play-fill");
  }
}
function renderTurntable() {
  const song = byId.get(lib.queue.current);
  if (!song) {
    setTurntable(false);
    return;
  }
  if (openOnPlay === song.id) {
    openOnPlay = undefined;
    closeDrawer();
    setTurntable(true);
  }
  if (turntable.hidden) return;
  $("recordTitle").textContent = $("recordTitle").title = song.title;
  $("recordArtist").textContent = $("recordArtist").title = song.artist;
  // 收藏和调整播放顺序也会收到曲库快照。只在切歌时重建唱片，以保留转角。
  if (recordId !== song.id) {
    recordId = song.id;
    turntable.querySelector(".record").innerHTML = art(song);
    requestLyrics(song.id);
  }
  updateDeck();
}
function toggleTurntable() {
  setTurntable(turntable.hidden);
  renderTurntable();
  renderFooter();
  observeArt();
}
document.addEventListener("pointermove", wakePlayer);
document.addEventListener("pointerdown", wakePlayer);
document.addEventListener("keydown", wakePlayer);

function updateStatus(next) {
  statusAt = performance.now();
  const changed =
    status.playing !== next.playing || status.id !== next.id || status.loading !== next.loading;
  status = next;
  const { loading, id, duration, progress, playing, position } = status;
  if (changed) {
    document.querySelector(".brand").classList.toggle("playing", playing && !loading);
    $("toggle").innerHTML = icon(
      loading ? "loader-2" : playing ? "player-pause-fill" : "player-play-fill",
    );
    $("toggle").title = loading ? "取消缓存" : playing ? "暂停" : "播放";
    $("toggle").classList.toggle("loading", loading);
    all(".feature").forEach(
      (el) =>
        (el.querySelector("i").innerHTML = icon(
          id === +el.dataset.id && playing ? "player-pause-fill" : "player-play-fill",
        )),
    );
    const num = document.querySelector(".song.active .normal");
    if (num)
      num.innerHTML = playing ? icon("chart-bar") : String(visible.findIndex((t) => t.id === id) + 1);
  }
  if (!busySeek) {
    $("seek").max = loading ? 1 : duration || 1;
    $("seek").disabled = loading || !duration || !(playing || position > 0);
    slider($("seek"), loading ? progress : position);
    $("elapsed").textContent = loading ? `${Math.round(100 * progress)}%` : clock(position);
    $("duration").textContent = clock(duration);
  }
  if (!turntable.hidden) updateDeck();
  if (lib?.portable) pod.update();
  if (lib?.portable || !turntable.hidden || lyricsOpen()) highlight();
}

function menu(anchor, items) {
  popup.innerHTML = items
    .map(
      ([action, label, svg, args = ""]) =>
        `<button data-action="${action}" ${args}>${icon(svg)}<span class="ell">${esc(label)}</span></button>`,
    )
    .join("");
  popup.hidden = false;
  const r = anchor.getBoundingClientRect();
  popup.style.left =
    Math.max(8, Math.min(innerWidth - popup.offsetWidth - 12, r.right - popup.offsetWidth)) + "px";
  popup.style.top =
    Math.max(
      8,
      r.bottom + popup.offsetHeight + 16 > innerHeight ? r.top - 6 - popup.offsetHeight : r.bottom + 6,
    ) + "px";
}
function more(anchor, id) {
  const attrs = `data-id="${id}"`;
  const entries = [
    ["enqueue", lib.queue.ids.includes(id) ? "已在播放队列" : "加入播放队列", "playlist-add", attrs],
    ["comments", "热门评论", "message", attrs],
    ["newList", "添加到新歌单", "plus", attrs],
    ...lib.lists.map((l, i) => [
      "inList",
      l.name,
      l.ids.includes(id) ? "circle-check" : "playlist",
      `${attrs} data-index="${i}"`,
    ]),
    ...(byId.get(id)?.source === "demo" ? [] : [["refreshCover", "重新获取封面", "disc", attrs]]),
    ...(byId.get(id)?.source === "local" ? [["uploadOne", "上传到 AIOps", "cloud-plus", attrs]] : []),
    ...(lib.uploads?.[id] ? [["cleanOne", "清理本地音频…", "trash", attrs]] : []),
    ["remove", "从曲库移除", "trash", attrs],
  ];
  menu(anchor, entries);
}
function dialog(title, body) {
  popup.hidden = true;
  modal.innerHTML = `<div class="frame-head"><h3>${esc(title)}</h3><button title="关闭" class="plain end" data-action="close">${icon("x")}</button></div>${body}`;
  if (!modal.open) modal.showModal();
  modal.querySelector("input:not([type=checkbox])")?.focus();
}
function confirmAction(title, text, action) {
  dialog(
    title,
    `<p>${esc(text)}</p><div class="actions"><button class="pill" data-action="close">取消</button><button class="pill primary" id="confirm">确定</button></div>`,
  );
  $("confirm").onclick = () => {
    modal.close();
    action();
  };
}
function newList(id) {
  dialog(
    "新建歌单",
    `<form id="new"><input id="name" placeholder="输入歌单名称" maxlength="60" required autocomplete="off"><div class="actions"><button class="primary pill">创建</button></div></form>`,
  );
  $("new").onsubmit = (e) => {
    e.preventDefault();
    const name = $("name").value.trim();
    if (!name || lib.lists.some((l) => l.name === name)) {
      $("name").setCustomValidity(name ? "已有同名歌单" : "请输入歌单名");
      $("name").reportValidity();
      return;
    }
    send("newList", { name, id });
    modal.close();
  };
  $("name").oninput = () => $("name").setCustomValidity("");
}
function certificateNotice() {
  return certificateException ? '<small class="certificate-warning">本次连接未验证 HTTPS 证书</small>' : "";
}
function settings() {
  dialog(
    "设置",
    `<div class="pref"><span>外观</span><button class="pill" data-action="dark">${icon(lib.dark ? "sun" : "moon")}切换到${lib.dark ? "浅" : "深"}色</button></div>
    <div class="pref"><span class="label">AIOps 服务器<small>${connected ? esc(lib.server) : "未连接"}</small>${certificateNotice()}</span>
    <button class="pill" data-action="server">${connected ? "浏览音乐" : "连接"}</button></div>
    <div class="pref"><span class="label">歌词与封面<small id="folderSummary"></small></span>
    <button class="pill" data-action="assetFolders">${icon("folder")}优先查找文件夹</button></div>
    <label class="pref auto-pref"><span>用简体中文显示 AI 识别的歌词<small>关闭后显示识别原文，歌词文件保持不变。</small></span>
    <input type="checkbox" id="simplifiedLyrics" role="switch" ${lib.simplified_lyrics !== false ? "checked" : ""}></label>
    <label class="pref auto-pref"><span>播放时自动识别节奏和缺失歌词<small>在本机分离人声后识别歌词，在歌曲目录（含 AIOps）新建同名 LRC，不覆盖已有歌词。首次按需从 GitHub 下载节奏模型（约 11&nbsp;MB）和人声分离模型（约 75&nbsp;MB），从 Hugging Face 下载歌词模型（约 190&nbsp;MB）。</small></span>
    <input type="checkbox" id="autoAnalysis" role="switch" ${lib.auto_analysis !== false ? "checked" : ""}></label>
    <label class="pref auto-pref"><span>自动联网匹配歌词<small>找不到本地或 AIOps 歌词时，仅向 LRCLIB 发送歌名和歌手。匹配成功后保存在本机。</small></span>
    <input type="checkbox" id="onlineLyrics" role="switch" ${lib.online_lyrics ? "checked" : ""}></label>
    <label class="pref auto-pref"><span>自动联网获取封面<small>缺少封面时，用歌手、歌名和专辑名查询酷狗音乐或 MusicBrainz，不上传音频。</small></span>
    <input type="checkbox" id="onlineCovers" role="switch" ${lib.online_covers ? "checked" : ""}></label>
    <p>空格键播放或暂停，左右方向键快退或快进 5 秒。点击「词」切换逐字或逐行显示，也可以关联歌词文件。</p>`,
  );
  renderFolderSettings();
  for (const option of ["simplifiedLyrics", "autoAnalysis", "onlineLyrics", "onlineCovers"]) {
    $(option).onchange = (e) => send(option, { enabled: e.target.checked });
  }
}
function folderSettings() {
  dialog(
    "优先查找文件夹",
    `<p>播放本地和 AIOps 音乐时，先在指定的本机文件夹及子文件夹中查找。手动关联的歌词始终优先。</p>
      <div id="folderRows"></div>
      <p class="folder-tip">文件名可用「歌手 - 歌名」或歌名，封面也可用专辑名。新增或改名后请重新扫描。</p>
      <div class="actions">
        <button class="back-settings" data-action="settings">${icon("chevron-left")}设置</button>
        <button id="rescanFolders" class="pill" data-action="rescanAssetFolders">重新扫描</button>
        <button class="primary pill" data-action="pickAssetFolder" data-kind="both">${icon("folder")}选择共用文件夹</button>
      </div>`,
  );
  renderFolderSettings();
}
function renderFolderSettings() {
  const paths = lib.asset_folders;
  const busy = folderStatus.lyrics?.busy || folderStatus.covers?.busy;
  const configured = paths.lyrics || paths.covers;
  if ($("folderSummary")) {
    const count = [paths.lyrics && "歌词", paths.covers && "封面"].filter(Boolean);
    $("folderSummary").textContent = busy
      ? "正在扫描文件夹…"
      : folderStatus.lyrics?.error || folderStatus.covers?.error
        ? "有文件夹无法读取"
        : configured
          ? `${count.join("和")}已指定文件夹`
          : "可指定本机文件夹";
  }
  const rows = $("folderRows");
  if (!rows) return;
  const row = (kind, label, svg, formats) => {
    const path = paths[kind],
      state = folderStatus[kind];
    const status = !path
      ? formats
      : state?.busy
        ? "扫描中…"
        : state?.error
          ? "无法读取，已沿用原匹配方式"
          : `找到 ${state?.count || 0} 个文件`;
    return `<section class="folder-row">
      <div class="line">${icon(svg)}<b>${label}文件夹</b>
        <small class="${state?.error ? "folder-warning" : ""}">${status}</small>
      </div>
      <div class="line">
        <span class="folder-path" title="${esc(path || "")}">${esc(path || "未指定")}</span>
        ${path ? `<button class="muted" data-action="clearAssetFolder" data-kind="${kind}" title="取消指定${label}文件夹，不删除文件">清除</button>` : ""}
        <button class="pill" data-action="pickAssetFolder" data-kind="${kind}" aria-label="选择${label}文件夹">${path ? "更换" : "选择"}</button>
      </div>
    </section>`;
  };
  rows.innerHTML =
    row("lyrics", "歌词", "file-music", "LRC · ELRC · YRC") +
    row("covers", "封面", "disc", "JPG · PNG · WebP");
  $("rescanFolders").disabled = !configured || !!busy;
}
/*TRANSFERS*/
let listing, pending;
function connect(url = lib.server) {
  dialog(
    "连接 AIOps",
    `<form id="connect">
    <fieldset>
      <label>服务器地址<input required type="url" id="url" placeholder="https://music.example.com" value="${esc(url)}" autocomplete="off" spellcheck="false"></label>
      <label>连接密钥<input required type="password" id="key" placeholder="64 位十六进制密钥" autocomplete="off" spellcheck="false"></label>
      <label class="pref auto-pref"><span>忽略 HTTPS 证书验证<small>仅限本次连接。开启后无法通过证书确认服务器身份。</small></span>
      <input type="checkbox" id="allowInvalidCertificate" role="switch" autocomplete="off"></label>
    </fieldset>
    <p>地址末尾无需添加 /v1，密钥仅在本次运行中使用。</p>
    <p class="error" id="error"></p><div class="actions"><button id="submit" class="primary pill">连接</button></div>
  </form>`,
  );
  const address = $("url");
  const exception = $("allowInvalidCertificate");
  let approvedAddress;
  address.oninput = () => {
    approvedAddress = null;
    exception.checked = false;
    exception.disabled = !/^https:\/\//i.test(address.value.trim()) || !address.validity.valid;
  };
  address.oninput();
  exception.onchange = () => {
    approvedAddress = exception.checked ? address.value.trim() : null;
  };
  $("connect").onsubmit = (e) => {
    e.preventDefault();
    const key = $("key").value.trim();
    if (!/^[a-f0-9]{64}$/i.test(key)) {
      $("error").textContent = "请输入 64 位十六进制密钥";
      return;
    }
    const url = address.value.trim();
    $("connect").querySelector("fieldset").disabled = true;
    $("submit").disabled = true;
    $("submit").textContent = "连接中…";
    $("error").textContent = "";
    send("connect", { url, key, allowInvalidCertificate: approvedAddress === url });
    $("key").value = "";
  };
  if (url) $("key").focus();
}
function browse(dir = "", recursive = false) {
  dialog(
    "AIOps 音乐",
    `<p class="line loading">${icon("loader-2")}${recursive ? "正在扫描子文件夹…" : "正在读取目录…"}</p><div class="actions"><button class="pill" data-action="close">取消</button></div>`,
  );
  send("browse", { dir, recursive });
}
function showListing(msg) {
  if (!modal.open) return;
  if (pending && pending.url === lib.server) {
    const { id, ids, openRecord } = pending;
    modal.close();
    if (openRecord) openOnPlay = id;
    send("play", { id, ids });
    pending = null;
    return;
  }
  if ($("connect") && musicFolder()) return browse(musicFolder());
  listing = msg;
  const { dir, folders, songs, recursive } = msg;
  if (recursive) {
    if (songs.length) {
      send("addRemote", { paths: songs, folder: dir });
      modal.close();
    } else
      dialog(
        "AIOps 音乐",
        `<p>此目录及子目录暂无音乐。挂载后可从本地上传歌曲。</p><div class="actions"><button class="pill" data-action="crumb" data-index="${dir ? dir.split("/").length : 0}">返回目录</button>${mountButton(dir)}</div>`,
      );
    return;
  }
  const path = dir.split("/").filter(Boolean);
  const navigation = `
    <div class="pref"><span class="label"><span>${esc(lib.server)}</span>${certificateNotice()}</span><button class="pill" data-action="disconnect">断开连接</button></div>
    <div class="crumb">${["工作目录", ...path].map((p, i) => `<button data-action="crumb" data-index="${i}">${esc(p)}</button>`).join(icon("chevron-right"))}</div>
    `;
  if (uploadSelection) return destination(msg, navigation);
  dialog("AIOps 音乐", navigation + `
    <div class="actions folder-tools"><button id="createDir">${icon("folder-plus")}新建文件夹</button><button class="pill end" data-action="recursive" title="记住此目录并添加所有子目录中的音乐">加载此目录及子目录</button></div>
    <div class="files">
    ${folders.map((f, i) => `<button data-action="openDir" data-index="${i}">${icon("folder")}<span class="ell">${esc(f.split("/").pop())}</span>${icon("chevron-right")}</button>`).join("")}
    ${songs.map((f, i) => `<label><input type="checkbox" value="${i}" checked>${icon("file-music")}<span class="ell">${esc(f.split("/").pop())}</span></label>`).join("")}
    ${!songs.length && !folders.length ? "<p>暂无音乐，挂载后可从本地上传歌曲。</p>" : ""}</div>
    <div class="actions">${songs.length ? '<button data-action="selectAll" id="selectAll">取消全选</button>' : ""}
    ${mountButton(dir)}
    ${songs.length ? `<button id="addSelected" class="primary pill">添加 ${songs.length} 首</button>` : ""}</div>`,
  );
  $("createDir").onclick = newRemoteFolder;
  modal.onchange = null;
  if (!songs.length) return;
  const selected = () => all(".files input:checked").map((el) => songs[+el.value]);
  modal.onchange = () => {
    const n = selected().length;
    $("addSelected").disabled = !n;
    $("addSelected").textContent = `添加 ${n} 首`;
    $("selectAll").textContent = n === songs.length ? "取消全选" : "全选";
  };
  $("addSelected").onclick = () => {
    send("addRemote", { paths: selected(), folder: dir });
    modal.close();
  };
}
modal.onclose = () => {
  uploadSelection = null;
  if (transfer) send("cancelTransfer");
  transfer = null;
  send("cancelBrowse");
  modal.onchange = null;
  modal.innerHTML = "";
  pending = null;
};
/*KARAOKE*/
let statusAt = 0,
  lyricFrame,
  lastMode;
let lines = [],
  activeLine = -1,
  lyricId,
  followTimer;
let models = {},
  analysis,
  tempo,
  lyricSource;

// 三个界面共用同一项识别任务。小屏幕仅在识别中或有拍速时替换“正在播放”。
function renderAnalysis() {
  document.body.classList.toggle("recognizing-lyrics", !!analysis?.lyrics);
  const progress = analysis?.progress == null ? "" : `${Math.round(analysis.progress)}%`;
  const stage = analysis ? [analysis.stage, progress].filter(Boolean).join(" ") : "";
  // 随身听小屏和带逐字按钮的标题栏只显示动作和整数拍速，完整阶段名可悬停查看。
  const bpm = tempo ? `${tempo.bpm} BPM` : "";
  for (const button of all(".analysis")) {
    const portable = button.id === "podAnalysis";
    button.hidden = portable && (!$("podMenu").hidden || (!analysis && !tempo));
    if (button.hidden) continue;
    let label = bpm || stage || "AI 识别";
    if (tempo && analysis) {
      if (!analysis.lyrics) label = `${bpm} · ${progress || "分析中"}`;
      else if (portable || lines[0]?.time != null)
        label = `${Math.round(tempo.bpm)} BPM ${analysis.stage.slice(0, 2)}${progress}`;
      else label = `${bpm} · ${stage}`;
    }
    button.dataset.action = analysis ? "cancelAnalysis" : "analysis";
    button.classList.toggle("has-tempo", !!tempo);
    button.title = analysis
      ? `${stage}，点击取消${analysis.automatic ? "本次自动" : ""}识别`
      : "AI 识别歌词和节奏";
    button.setAttribute("aria-label", bpm ? `${bpm}，${button.title}` : button.title);
    button.innerHTML = `<span class="ell">${esc(label)}</span>${analysis ? icon("x") : ""}`;
  }
  $("podHeading").hidden = !$("podAnalysis").hidden;
}
function openAnalysis() {
  const id = lib.queue.current;
  const song = byId.get(id);
  if (!song) return toast("请先选择歌曲");
  if (analysis) return send("cancelAnalysis", { id });
  if (song.source === "remote" && (status.id !== id || !status.cached))
    return toast("请先播放这首 AIOps 歌曲，等待缓存完成");
  if (!lyricSource) return toast("正在匹配歌词，请稍后再试");

  const demo = song.source === "demo";
  const allowLyrics = !demo && lyricSource !== "manual";
  const downloads = [];
  if (!models.tempo) downloads.push("节奏 · GitHub · 约 11 MB");
  if (allowLyrics && !models.vocals) downloads.push("人声分离 · GitHub · 约 75 MB");
  if (allowLyrics && !models.lyrics) downloads.push("歌词 · Hugging Face · 约 190 MB");
  const note = demo
    ? "试听曲为纯音乐，可识别节奏。"
    : !allowLyrics
      ? "已保留手动关联的歌词。恢复自动匹配后可识别歌词。"
      : `识别的歌词会优先显示，并在${song.source === "remote" ? "AIOps " : ""}歌曲目录新建同名 LRC，已有歌词不覆盖。`;
  dialog(
    "AI 识别",
    `<section id="analysisPrompt" data-id="${id}">
      <h4 class="ell">${esc(song.title)}</h4>
      <p>${note}音频仅在本机分析，结果可能有误。切歌会取消识别。</p>
      ${downloads.length ? `<p>选择后按需下载模型<br>${downloads.join("<br>")}</p>` : ""}
      <div class="actions">
        <button id="analyzeTempo" data-action="analyze" data-download="${!models.tempo}" class="pill${allowLyrics ? "" : " primary"}">仅节奏</button>
        ${allowLyrics ? `<button id="analyzeLyrics" data-action="analyze" data-download="${downloads.length > 0}" class="pill primary">歌词和节奏</button>` : ""}
      </div>
    </section>`,
  );
}
function lyricsOpen() {
  return !drawer.hidden && drawer.dataset.mode === "lyrics";
}
function requestLyrics(id) {
  lyricId = id;
  findingLyrics(id);
  send("lyrics", { id });
}
function closeDrawer() {
  if (drawer.hidden) return;
  if (drawer.dataset.mode === "comments") comments.close();
  drawer.hidden = true;
}
function renderDrawer() {
  const queue = drawer.dataset.mode === "queue";
  const { current, ids } = lib.queue;
  const t = byId.get(current);
  drawer.innerHTML = `<div class="frame-head"><h3>${queue ? `播放队列 <small>${ids.length} 首</small>` : '歌词 <small id="lyricSource"></small>'}</h3>
  ${!queue && t ? '<button class="analysis" hidden></button>' : ""}
  <button class="plain end" data-action="closeDrawer" title="收起">${icon("x")}</button></div>
  ${
    queue
      ? `<div class="scroll">${
          ids
            .map((id) => {
              const song = byId.get(id);
              return song
                ? `<div class="line ${id === current ? "on" : ""}"><div class="track">${coverButton(song)}<button class="label" data-action="jump" data-id="${id}"><b>${esc(song.title)}</b><small>${esc(song.artist)} · ${sources[song.source]}</small></button></div>
    <button class="plain end" data-action="dequeue" data-id="${id}" title="移出队列">${icon("x")}</button></div>`
                : "";
            })
            .join("") || "<p>队列为空</p>"
        }</div>`
      : `<div class="now">${coverButton(t)}<h2 class="ell">${esc(t?.title || "未选择歌曲")}</h2><p class="ell">${esc(t?.artist || "")}</p></div>
      <div id="lines" class="scroll"></div><div id="lyricActions" hidden></div>`
  }`;
  if (!queue && t) requestLyrics(current);
}
const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
function centerLine(smooth) {
  const area = lib?.portable ? $("podLines") : recordLines;
  const row = area.children[activeLine];
  if (!area.clientHeight || !row || followTimer) return;
  area.scrollTo({
    top: row.offsetTop + row.offsetHeight / 2 - area.clientHeight * (lib.portable ? 0.5 : 0.34),
    behavior: smooth && !reducedMotion.matches ? "smooth" : "auto",
  });
}
// 暂时让用户浏览其他句子，再回到播放位置。
recordLines.onwheel = $("podLines").onwheel = () => {
  clearTimeout(followTimer);
  followTimer = setTimeout(() => {
    followTimer = undefined;
    centerLine(true);
  }, 3200);
};
const lyricResize = new ResizeObserver(() => centerLine(false));
lyricResize.observe(recordLines);
lyricResize.observe($("podLines"));
function describeLyricMode(line) {
  const label = lib.lyrics_by_line
    ? "逐行"
    : line?.words?.length
      ? "逐字同步"
      : karaoke.usesBeats(line)
        ? "节奏估算"
        : "逐字估算";
  const help = lib.lyrics_by_line ? "切换到逐字点亮" : "切换到逐行高亮";
  for (const button of all('[data-action="lyricMode"]')) {
    button.hidden = lines[0]?.time == null;
    button.textContent = label;
    button.title = help;
    button.setAttribute("aria-label", label + "，" + help);
  }
}
function highlight(smooth = true) {
  cancelAnimationFrame(lyricFrame);
  if (!lib.portable && turntable.hidden && !lyricsOpen()) return;
  if (lyricId !== status.id) return;
  // Rust 每 250 ms 校正一次播放位置。两个消息之间用单调时钟插值，
  // 暂停、缓冲或丢失更新时不继续跑，跳转后直接按新进度重画。
  const elapsed = status.playing && !status.loading ? (performance.now() - statusAt) / 1000 : 0;
  const time = status.position + Math.min(0.4, elapsed);
  const timed = lines[0]?.time != null;
  const playing = status.playing && !status.loading && elapsed < 0.4;
  const pulse = tempo && !reducedMotion.matches;
  if (playing && (pulse || (timed && !lib.lyrics_by_line)))
    lyricFrame = requestAnimationFrame(() => highlight());
  if (tempo)
    document.body.classList.toggle("on-beat", playing && pulse && karaoke.onBeat(tempo.beats, time));
  if (!timed) return;
  let i = activeLine;
  while (i >= 0 && lines[i].time > time) i--;
  while (i + 1 < lines.length && lines[i + 1].time <= time) i++;
  if (i === activeLine && lastMode === lib.lyrics_by_line) {
    karaoke.paint(time, reducedMotion.matches);
    return;
  }
  lastMode = lib.lyrics_by_line;
  const rows = [];
  for (const area of [
    lyricsOpen() && $("lines"),
    !turntable.hidden && recordLines,
    lib.portable && $("podLines"),
  ]) {
    if (!area) continue;
    area.children[activeLine]?.classList.remove("on");
    const row = area.children[i];
    if (row) {
      row.classList.add("on");
      rows.push(row);
    }
  }
  activeLine = i;
  describeLyricMode(lines[i] ?? lines[0]);
  karaoke.mount(rows, lib.lyrics_by_line ? null : lines[i], lines[i + 1]?.time, status.duration);
  karaoke.paint(time, reducedMotion.matches);
  if (lyricsOpen()) {
    $("lines").children[i]?.scrollIntoView({
      block: "center",
      behavior: smooth && !reducedMotion.matches ? "smooth" : "auto",
    });
  }
  if (i < 0) (lib.portable ? $("podLines") : recordLines).scrollTop = 0;
  else centerLine(smooth);
}
const lyricSources = {
  manual: "手动关联",
  ai: "AI 识别",
  folder: "指定文件夹",
  local: "本地文件",
  remote: "AIOps 文件",
  embedded: "内嵌歌词",
  online: "LRCLIB",
};
function findingLyrics(id) {
  if (id !== lyricId) return;
  renderAnalysis();
  cancelAnimationFrame(lyricFrame);
  karaoke.clear();
  $("lyricMode").hidden = true;
  lines = [];
  activeLine = -1;
  clearTimeout(followTimer);
  followTimer = undefined;
  if (lib.portable) pod.lyrics("");
  if (lyricsOpen()) {
    $("lyricActions").hidden = true;
    $("lyricSource").textContent = "";
    $("lines").innerHTML = "<p>正在匹配歌词…</p>";
  }
  if (!turntable.hidden) {
    recordLines.className = "";
    recordLines.innerHTML = '<div class="lyric-empty">正在匹配歌词…</div>';
  }
}
function showLyrics(msg) {
  if (msg.id !== lyricId || msg.id !== lib.queue.current) return;
  if (!lib.portable && turntable.hidden && !lyricsOpen()) return;
  cancelAnimationFrame(lyricFrame);
  karaoke.clear();
  lines = msg.lines;
  lyricSource = msg.source;
  tempo = msg.tempo;
  renderAnalysis();
  const demo = byId.get(lyricId)?.source === "demo";
  const manual = msg.source === "manual";
  const timed = lines[0]?.time != null;
  const offer = !demo && !lib.online_lyrics && !status.loading;
  const content = lines.length
    ? lines
        .map((line) =>
          line.time == null
            ? `<p>${esc(line.text)}</p>`
            : `<button data-action="line" data-seconds="${line.time}">${esc(line.text)}</button>`,
        )
        .join("")
    : `<div class="lyric-empty">
      <span class="lyric-pending" role="status">正在识别歌词…</span>
      <div class="lyric-fallback">${esc(msg.message || "暂无歌词")}
      ${offer ? '<button class="pill" data-action="enableLyrics">开启自动联网匹配</button><small>仅向 LRCLIB 发送歌名和歌手</small>' : ""}</div></div>`;
  if (lib.portable) pod.lyrics(lines.length ? content : "", timed);
  if (lyricsOpen()) {
    $("lyricSource").textContent = lines.length
      ? `${lyricSources[msg.source]} · ${msg.message || (timed ? "同步歌词" : "纯文本")}`
      : "";
    const actions = $("lyricActions");
    actions.hidden = false;
    actions.innerHTML = `
    ${
      manual || msg.source === "ai"
        ? '<button data-action="unlinkLyrics">恢复自动匹配</button>'
        : demo
          ? ""
          : '<button data-action="refreshLyrics">重新匹配</button>'
    }
    <button data-action="linkLyrics">${manual ? "更换" : "关联"}歌词</button>
    ${timed ? '<button data-action="lyricMode"></button>' : ""}`;
    $("lines").innerHTML = content;
  }
  if (!turntable.hidden) {
    recordLines.className = timed ? "timed" : lines.length ? "plain" : "";
    recordLines.innerHTML = content;
    if (!lines.length && !status.loading) {
      recordLines.firstElementChild.insertAdjacentHTML(
        "beforeend",
        '<button class="pill" data-action="linkLyrics">关联歌词</button>',
      );
    }
    recordLines.scrollTop = 0;
  }
  activeLine = -1;
  describeLyricMode(lines[0]);
  highlight(false);
}

function play(id, ids, openRecord = false) {
  const t = byId.get(id);
  if (!t) return;
  if (t.source === "remote" && (!connected || t.server !== lib.server)) {
    pending = { url: t.server, id, ids, openRecord };
    connect(t.server);
  } else {
    openOnPlay = openRecord ? id : undefined;
    send("play", { id, ids });
  }
}
function activate(el) {
  const { action, page, index, sort } = el.dataset;
  const id = Number(el.closest("[data-id]")?.dataset.id) || undefined;
  const ids = () => visible.map((t) => t.id);
  switch (action) {
    case "page":
      showPage(page);
      break;
    case "forward":
      showPage(trail[++cursor], false);
      break;
    case "back":
      showPage(trail[--cursor], false);
      break;
    case "sort":
      order = sortKey === sort ? -order : 1;
      sortKey = sort;
      renderMusic();
      observeArt();
      break;
    case "playAll":
      play(visible[0]?.id, ids());
      break;
    case "turntable":
      if (id === lib.queue.current) toggleTurntable();
      else play(id, el.closest(".song") ? ids() : undefined, true);
      break;
    case "closeTurntable":
      toggleTurntable();
      break;
    case "play":
      if (el.classList.contains("feature") && status.id === id && (status.playing || status.position))
        send("toggle");
      else play(id, ids());
      break;
    case "jump":
      play(id);
      break;
    case "more":
      more(el, id);
      break;
    case "add":
      menu(el, [
        ["file", "添加本地文件", "file-music"],
        ["folder", "添加本地文件夹", "folder-plus"],
        ["server", "添加 AIOps 音乐", "cloud-plus"],
        ["uploadMusic", "上传到 AIOps", "cloud"],
      ]);
      break;
    case "file":
    case "folder":
      send("pick", { folder: action === "folder" });
      break;
    case "uploadOne":
      chooseDestination([id]);
      break;
    case "uploadMusic":
      selectUploads();
      break;
    case "cleanOne":
      confirmCleanup([id]);
      break;
    case "server":
      connected ? browse(musicFolder()) : connect();
      break;
    case "disconnect":
      send("disconnect");
      modal.close();
      break;
    case "mountFolder":
      send("mountFolder", { server: lib.server, dir: listing.dir });
      modal.close();
      break;
    case "rootFolder":
      browse();
      break;
    case "crumb":
      browse(listing.dir.split("/").slice(0, +index).join("/"));
      break;
    case "openDir":
      browse(listing.folders[+index]);
      break;
    case "recursive":
      browse(listing.dir, true);
      break;
    case "selectAll": {
      const check = !!document.querySelector(".files input:not(:checked)");
      all(".files input").forEach((box) => (box.checked = check));
      modal.onchange();
      break;
    }
    case "assetFolders":
      folderSettings();
      break;
    case "pickAssetFolder":
    case "clearAssetFolder":
      send(action, { kind: el.dataset.kind });
      break;
    case "settings":
      settings();
      break;
    case "close":
      modal.close();
      break;
    case "closeDrawer":
      closeDrawer();
      break;
    case "comments":
      comments.open(id ?? lib.queue.current);
      break;
    case "commentPlatform":
      comments.select(el.dataset.platform);
      break;
    case "commentFilter":
      comments.filter(el.dataset.filter);
      break;
    case "commentVersion":
      comments.version(el.dataset.version);
      break;
    case "refreshComments":
      comments.refresh();
      break;
    case "lyrics":
    case "queue":
      if (drawer.dataset.mode === "comments") closeDrawer();
      drawer.hidden = !drawer.hidden && drawer.dataset.mode === action;
      drawer.dataset.mode = action;
      if (!drawer.hidden) {
        renderDrawer();
        observeArt();
      }
      break;
    case "enableLyrics":
      send("onlineLyrics", { enabled: true });
      break;
    case "analysis":
    case "cancelAnalysis":
      openAnalysis();
      break;
    case "analyze":
      modal.close();
      if (id === lib.queue.current)
        send(action, { id, lyrics: el.id === "analyzeLyrics", download: el.dataset.download === "true" });
      break;
    case "linkLyrics":
    case "unlinkLyrics":
    case "refreshLyrics":
      send(action, { id: lyricId });
      break;
    case "line":
      clearTimeout(followTimer);
      followTimer = undefined;
      send("seek", { seconds: +el.dataset.seconds });
      break;
    case "newList":
      newList(id);
      break;
    case "deleteList": {
      const idx = +view.slice(5);
      confirmAction("删除歌单", `删除「${lib.lists[idx].name}」？歌曲会保留在曲库中。`, () => {
        send("deleteList", { index: idx });
        trail = ["home"];
        cursor = 0;
        showPage("home", false);
      });
      break;
    }
    case "refreshCover":
      toast("正在查找封面…");
      send(action, { id });
      break;
    case "remove":
      confirmAction("从曲库移除", `移除「${byId.get(id).title}」？原始文件会保留。`, () =>
        send(action, { id }),
      );
      break;
    case "inList":
      send(action, { index: +index, id });
      break;
    case "mute":
      volume(+$("volume").value ? 0 : unmuted);
      break;
    case "repeat":
      toast(["列表循环", "单曲循环", "顺序播放"][lib.queue.repeat]);
      send(action);
      break;
    case "shuffle":
      toast(lib.queue.shuffle ? "已关闭随机播放" : "已开启随机播放");
      send(action);
      break;
    case "enqueue":
      if (!lib.queue.ids.includes(id)) toast("已加入播放队列");
      send(action, { id });
      break;
    case "dark":
      if (modal.open) modal.close();
      send(action);
      break;
    default:
      send(action, { id });
  }
}
document.addEventListener("click", (e) => {
  const el = e.target.closest("[data-action]");
  popup.hidden = true;
  if (
    !modal.open &&
    !drawer.contains(e.target) &&
    el?.dataset.action !== "comments" &&
    !e.target.closest("footer") &&
    !popup.contains(e.target)
  )
    closeDrawer();
  if (el && !el.disabled) activate(el);
});
document.addEventListener("mousedown", (e) => {
  if (e.button === 0 && e.target.closest("[data-drag]") && !e.target.closest("button,input,label"))
    send("dragWindow");
});
document.addEventListener("contextmenu", (e) => {
  const row = e.target.closest(".song");
  if (row) {
    e.preventDefault();
    more(row.querySelector(".track"), +row.dataset.id);
  } else if (!e.target.closest("input")) e.preventDefault();
});
document.addEventListener("dblclick", (e) => {
  const row = e.target.closest(".song");
  if (row && !e.target.closest("button"))
    play(
      +row.dataset.id,
      visible.map((t) => t.id),
    );
});
document.addEventListener("keydown", (e) => {
  if (modal.open) return;
  if (!drawer.hidden && drawer.dataset.mode === "comments") {
    if (e.key === "Escape") {
      e.preventDefault();
      closeDrawer();
      return;
    }
    if (drawer.contains(e.target)) return;
  }
  if (lib?.portable && pod.keydown(e)) {
    e.preventDefault();
    return;
  }
  if (e.key === "Escape") {
    if (!drawer.hidden || !popup.hidden) popup.hidden = drawer.hidden = true;
    else if (!turntable.hidden) toggleTurntable();
    if (document.activeElement === search) search.blur();
    return;
  }
  if ((e.ctrlKey || e.metaKey) && e.key === "f") {
    e.preventDefault();
    if (!turntable.hidden) toggleTurntable();
    search.focus();
    search.select();
    return;
  }
  if (e.target.matches("input") || e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.code === "Space") {
    e.preventDefault();
    if (!e.repeat) send("toggle");
  }
  if (["ArrowLeft", "ArrowRight"].includes(e.key) && !$("seek").disabled) {
    e.preventDefault();
    send("seek", { seconds: status.position + (e.key === "ArrowLeft" ? -5 : 5) });
  }
});
search.oninput = () => {
  limit = 150;
  renderMusic();
  observeArt();
  $("main").scrollTop = 0;
  closeDrawer();
};
$("volume").oninput = (e) => volume(+e.target.value);
$("seek").oninput = (e) => {
  busySeek = true;
  slider(e.target, e.target.value);
  $("elapsed").textContent = clock(+e.target.value);
};
$("seek").onchange = (e) => {
  busySeek = false;
  send("seek", { seconds: +e.target.value });
};
$("seek").onpointercancel = () => (busySeek = false);
window.receive = (msg) => {
  switch (msg.event) {
    case "library": {
      if (lib?.queue.current !== msg.data.queue.current) {
        if ($("analysisPrompt")) modal.close();
        analysis = tempo = lyricSource = undefined;
        document.body.classList.remove("on-beat");
        renderAnalysis();
      }
      const retryLyrics =
        (lib?.portable || !turntable.hidden) &&
        lyricId != null &&
        lyricId === msg.data.queue.current &&
        ((folderStatus.lyrics?.busy && !msg.folders.lyrics?.busy) ||
          lib.online_lyrics !== msg.data.online_lyrics);
      if (coverRevision !== msg.coverRevision) {
        coverRevision = msg.coverRevision;
        requested.clear();
        covers.clear();
      }
      folderStatus = msg.folders;
      if (
        lib?.online_covers !== msg.data.online_covers ||
        connected !== msg.connected ||
        lib?.server !== msg.data.server
      ) {
        requested.clear();
        for (const [id, data] of covers) if (!data) covers.delete(id);
      }
      lib = msg.data;
      connected = msg.connected;
      certificateException = connected && msg.allowInvalidCertificate === true;
      render(msg.commentDatabase ?? null);
      if (lastMode !== lib.lyrics_by_line && lines.length) {
        describeLyricMode(lines[activeLine] ?? lines[0]);
        highlight(false);
      }
      if (retryLyrics && !lyricsOpen()) requestLyrics(lyricId);
      renderFolderSettings();
      break;
    }
    case "compactWindow":
      document.documentElement.classList.toggle("frameless", msg.active);
      break;
    case "waveform":
      spectrum.receive(msg);
      break;
    case "status":
      updateStatus(msg);
      break;
    case "models":
      models = msg;
      break;
    case "tempo":
      if (msg.id === lib.queue.current) {
        tempo = msg.tempo;
        renderAnalysis();
        highlight(false);
      }
      break;
    case "analysis":
      if (msg.id === lib.queue.current) {
        const changed = !!analysis !== msg.busy;
        analysis = msg.busy ? msg : undefined;
        if (changed) pod.refreshOptions();
        renderAnalysis();
      }
      break;
    case "cover":
      requested.delete(msg.id);
      if (!byId.has(msg.id)) break;
      covers.delete(msg.id);
      covers.set(msg.id, msg.data);
      if (covers.size > 128) covers.delete(covers.keys().next().value);
      all(`[data-cover="${msg.id}"]`).forEach((el) => {
        observer.unobserve(el);
        visibleArt.delete(el);
        if (msg.data) paintCover(el, msg.data);
        else {
          el.style.backgroundImage = "";
          el.innerHTML = icon("disc");
        }
      });
      break;
    case "findingLyrics":
      findingLyrics(msg.id);
      break;
    case "lyrics":
      showLyrics(msg);
      break;
    case "comments":
      comments.receive(msg);
      break;
    case "transferProgress":
    case "transferDone":
    case "transferError":
      transferEvent(msg);
      break;
    case "listing":
      showListing(msg);
      break;
    case "needConnect":
      pending = msg;
      connect(msg.url);
      break;
    case "browseError":
      if ($("error")) {
        $("connect").querySelector("fieldset").disabled = false;
        $("error").textContent = msg.text;
        $("submit").disabled = false;
        $("submit").textContent = "重新连接";
      } else if (modal.open)
        dialog(
          "读取失败",
          `<p>${esc(msg.text)}</p><div class="actions"><button class="pill" data-action="disconnect">断开连接</button><button class="pill primary" data-action="rootFolder">返回工作目录</button></div>`,
        );
      break;
    case "localRefresh":
      refreshingLocal = msg.busy;
      renderLocalRefresh();
      if (!refreshingLocal) {
        const result = msg.count ? `新增 ${msg.count} 首本地歌曲` : "暂无新增歌曲";
        toast(result + (msg.failed ? `，有 ${msg.failed} 项无法读取` : ""));
      }
      break;
    case "imported":
      if (lib.portable) pod.resetList();
      showPage(msg.source);
      if (msg.count) toast(`已添加 ${msg.count} 首歌曲`);
      else if (msg.foldersAdded) toast("已记住文件夹，添加新歌后点击「刷新」");
      else toast("没有新歌曲，已跳过重复或不支持的文件");
      break;
    case "toast":
      toast(msg.text);
      break;
    case "drag":
      $("drop").hidden = !msg.active;
      break;
  }
};
const comments = createComments();
const pod = createPortable();
const spectrum = createSpectrum($("podWaveform"), $("toggleSpectrum"));
send("ready");
