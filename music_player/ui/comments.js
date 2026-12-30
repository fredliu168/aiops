// 面板不跟随自动切歌。AIOps 曲目优先读取同名评论，本地曲目优先查评论库。
function createComments() {
  const names = { aiops: "AIOps", local: "本地", qq: "QQ 音乐", netease: "网易云音乐" };
  const cache = new Map();
  const date = new Intl.DateTimeFormat("zh-CN", { year: "numeric", month: "long", day: "numeric" });
  let songId,
    platform = "qq",
    serial = 0,
    pending;
  let database = null,
    manual,
    page,
    selected,
    category;
  function resetPage() {
    page = selected = category = undefined;
  }
  function sync(file = database) {
    const changed = database !== file || manual !== lib.comment_file;
    database = file;
    manual = lib.comment_file;
    for (const button of all('footer [data-action="comments"], .pod-bar [data-action="comments"]')) {
      button.disabled = !byId.has(lib.queue.current);
      button.setAttribute("aria-expanded", String(songId != null && songId === lib.queue.current));
    }
    if (songId != null) {
      if (!byId.has(songId)) return closeDrawer();
      $("commentCurrent").hidden = !byId.has(lib.queue.current) || songId === lib.queue.current;
      if (changed && platform !== "aiops") {
        platform = "local";
        resetPage();
        load();
      }
    }
  }
  function cancel() {
    if (pending) send("cancelComments");
    pending = undefined;
  }
  function close() {
    cancel();
    resetPage();
    songId = undefined;
    drawer.replaceChildren();
    if (drawer.parentElement === $("podLibrary")) popup.before(drawer);
    sync();
  }
  function open(id) {
    const song = byId.get(id);
    if (!song) return toast("请先选择歌曲");
    if (id === songId) return closeDrawer();
    songId = id;
    resetPage();
    if (song.source === "remote") platform = "aiops";
    else if (database) platform = "local";
    else if (platform === "aiops") platform = "qq";
    if (lib.portable && !$("podLibrary").hidden) $("podLibrary").append(drawer);
    drawer.dataset.mode = "comments";
    drawer.hidden = false;
    drawer.innerHTML = `<div class="frame-head">
      <h3 id="commentTitle">热门评论</h3><small id="commentCount"></small>
      <button class="plain end" data-action="refreshComments" title="刷新评论" aria-label="刷新评论">${icon("refresh")}</button>
      <button class="plain" data-action="closeDrawer" title="收起评论" aria-label="收起评论">${icon("x")}</button>
    </div>
    <div class="comment-song">
      ${art(song)}
      <span class="label"><b>${esc(song.title)}</b><small>${esc(song.artist)}</small></span>
      <button data-action="comments" id="commentCurrent" hidden>看当前歌曲</button>
    </div>
    <div class="comment-sources" role="group" aria-label="评论平台">
      ${Object.entries(names)
        .filter(([key]) => key !== "aiops" || song.source === "remote")
        .map(
          ([key, name]) =>
            `<button data-action="commentPlatform" data-platform="${key}">${name}</button>`,
        )
        .join("")}
    </div>
    <div id="localTools" hidden></div>
    <div id="commentList" class="scroll" role="region" tabindex="0" aria-label="评论列表"></div>`;
    sync();
    observeArt();
    load();
  }
  function load(force = false) {
    cancel();
    const song = byId.get(songId);
    const key = JSON.stringify([songId, platform, song.title, song.artist, song.album, song.duration]);
    for (const tab of drawer.querySelectorAll("[data-platform]"))
      tab.setAttribute("aria-pressed", String(tab.dataset.platform === platform));
    const saved = platform === "local" || platform === "aiops";
    $("commentTitle").textContent = saved ? names[platform] + "评论" : "热门评论";
    $("localTools").hidden = !saved;
    page = undefined;
    if (saved) tools();
    const list = $("commentList");
    list.scrollTop = 0;
    $("commentCount").textContent = "";
    const cached = cache.get(key);
    if (!force && cached && performance.now() - cached.at < 300000) return render(cached.items);
    if (platform === "local" && !database)
      return render([], "请选择本地评论库，或将 comments.sqlite 放在歌词或封面文件夹中。");
    if (song.source === "demo") return render([], "试听曲没有对应的评论");
    list.setAttribute("aria-busy", "true");
    list.innerHTML = `<div class="comment-state loading" role="status">${icon("loader-2")}正在查找${names[platform]}${saved ? "评论" : "热评"}…</div>`;
    drawer.querySelector('[data-action="refreshComments"]').disabled = true;
    pending = { request: ++serial, key };
    send("comments", {
      id: songId,
      platform,
      request: serial,
      ...(saved && selected ? { version: selected } : {}),
    });
  }
  function tools(filters = "") {
    const versions = page?.versions ?? [];
    const choices =
      versions.length > 1
        ? versions
            .map(
              (v) =>
                `<button data-action="commentVersion" data-version="${esc(v.id)}" aria-pressed="${v.id === selected}">编号 ${esc(v.id)} · ${esc(v.count)} 条</button>`,
            )
            .join("")
        : "";
    const hint = database ? `更换评论库 · ${database}` : "选择本地评论库";
    const picker = platform === "local"
      ? `<button class="local-file" data-action="pickCommentFile" title="${esc(hint)}" aria-label="选择本地评论库">${icon("folder")}${filters ? "" : database ? "更换评论库" : "选择评论库"}</button>
         ${manual ? `<button data-action="clearCommentFile" aria-label="恢复自动查找评论库" title="恢复自动查找评论库">${icon("x")}</button>` : ""}`
      : "";
    $("localTools").innerHTML = `
      ${filters || picker ? `<div class="local-bar">${filters}${picker}</div>` : ""}
      ${choices ? `<div class="local-versions" role="group" aria-label="歌曲版本">${choices}</div>` : ""}`;
  }
  function filter(key) {
    if (!page) return;
    const groups = {
      hot: page.items.filter((item) => item.hot),
      latest: page.items.filter((item) => item.latest).sort((a, b) => b.time - a.time),
      all: page.items,
    };
    category = groups[key]?.length
      ? key
      : groups.hot.length
        ? "hot"
        : groups.latest.length
          ? "latest"
          : "all";
    const filters = Object.entries({ hot: "热门", latest: "最新", all: "全部" })
      .map(
        ([k, label]) =>
          `<button data-action="commentFilter" data-filter="${k}" aria-pressed="${k === category}" ${groups[k].length ? "" : "disabled"}>${label} ${groups[k].length}</button>`,
      )
      .join("");
    tools(page.items.length ? filters : "");
    render(groups[category], page.error);
  }
  function version(id) {
    if (selected === id || !page?.versions?.some((v) => v.id === id)) return;
    selected = id;
    category = undefined;
    load();
  }
  function content(item) {
    // 部分旧热评的时间字段只剩下几千万秒，换算后落在 1971 年。
    const stamp =
      item.time >= Date.UTC(2000, 0, 1) && item.time <= Date.now() ? date.format(item.time) : "";
    const likes = item.likes.toLocaleString("zh-CN");
    return `<div class="comment-meta">
        <b class="ell" dir="auto">${esc(item.author)}</b>
        <span class="comment-likes" aria-label="${likes} 人点赞">${icon("heart")}${likes}</span>
      </div>
      <p dir="auto">${esc(item.text)}</p>
      <time>${stamp}</time>`;
  }
  function entry(item, index) {
    const initial = Array.from(item.author)[0] || "听";
    const replies = item.replies ?? [];
    return `<article>
      <span class="comment-avatar tone-${index % 4}" aria-hidden="true">${esc(initial)}</span>
      ${content(item)}
      ${replies.length ? `<details><summary>${replies.length} 条回复</summary>${replies.map((r) => `<div class="comment-reply">${content(r)}</div>`).join("")}</details>` : ""}
    </article>`;
  }
  function render(items, error) {
    const list = $("commentList");
    list.scrollTop = 0;
    list.setAttribute("aria-busy", "false");
    drawer.querySelector('[data-action="refreshComments"]').disabled = false;
    $("commentCount").textContent = items.length ? items.length + " 条" : "";
    if (items.length) {
      list.innerHTML =
        items.map(entry).join("") +
        (page?.truncated ? '<p class="comment-limit">评论或回复较多，仅显示部分内容</p>' : "");
      return;
    }
    const local = platform === "local";
    const retry = error && (!local || database) && byId.get(songId)?.source !== "demo";
    const empty = local || platform === "aiops"
      ? page?.versions?.length > 1 && !selected
        ? "找到多个同名版本，请选择上方的歌曲编号"
        : local ? "这个版本还没有保存的评论" : "AIOps 上还没有这首歌的评论"
      : "这首歌在" + names[platform] + "暂无热评";
    list.innerHTML = `<div class="comment-state" role="status">${icon("message")}
      <p>${esc(error || empty)}</p>
      ${retry ? '<button data-action="refreshComments">重新加载</button>' : ""}
    </div>`;
  }
  function receive(msg) {
    if (!pending || msg.request !== pending.request || msg.id !== songId || msg.platform !== platform)
      return;
    if (platform === "local" || platform === "aiops") {
      pending = undefined;
      page = msg;
      selected = msg.versions?.length > 1 ? msg.selected : undefined;
      return filter(category);
    }
    if (!msg.error) {
      cache.delete(pending.key);
      cache.set(pending.key, { at: performance.now(), items: msg.items });
      if (cache.size > 16) cache.delete(cache.keys().next().value);
    }
    pending = undefined;
    render(msg.items, msg.error);
  }
  function select(next) {
    if (platform === next || (next === "aiops" && byId.get(songId)?.source !== "remote")) return;
    resetPage();
    platform = next;
    load();
  }
  return { open, close, sync, select, receive, filter, version, refresh: () => load(true) };
}
