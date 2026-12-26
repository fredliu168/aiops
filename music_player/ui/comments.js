// 按用户选择的歌曲和平台查热评。面板不跟随自动切歌，也不预取其他歌曲。
function createComments() {
  const names = { qq: "QQ 音乐", netease: "网易云音乐" };
  const cache = new Map();
  const date = new Intl.DateTimeFormat("zh-CN", { year: "numeric", month: "long", day: "numeric" });
  let songId,
    platform = "qq",
    serial = 0,
    pending;
  function sync() {
    for (const button of all('footer [data-action="comments"], .pod-bar [data-action="comments"]')) {
      button.disabled = !byId.has(lib.queue.current);
      button.setAttribute("aria-expanded", String(songId != null && songId === lib.queue.current));
    }
    if (songId != null) {
      if (!byId.has(songId)) return closeDrawer();
      $("commentCurrent").hidden = !byId.has(lib.queue.current) || songId === lib.queue.current;
    }
  }
  function cancel() {
    if (pending) send("cancelComments");
    pending = undefined;
  }
  function close() {
    cancel();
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
    if (lib.portable && !$("podLibrary").hidden) $("podLibrary").append(drawer);
    drawer.dataset.mode = "comments";
    drawer.hidden = false;
    drawer.innerHTML = `<div class="frame-head">
      <h3>热门评论</h3><small id="commentCount"></small>
      <button class="plain end" data-action="refreshComments" title="刷新热评" aria-label="刷新热评">${icon("refresh")}</button>
      <button class="plain" data-action="closeDrawer" title="收起评论" aria-label="收起评论">${icon("x")}</button>
    </div>
    <div class="comment-song">
      ${art(song)}
      <span class="label"><b>${esc(song.title)}</b><small>${esc(song.artist)}</small></span>
      <button data-action="comments" id="commentCurrent" hidden>看当前歌曲</button>
    </div>
    <div class="comment-sources" role="group" aria-label="评论平台">
      ${Object.entries(names)
        .map(
          ([key, name]) =>
            `<button data-action="commentPlatform" data-platform="${key}">${name}</button>`,
        )
        .join("")}
    </div>
    <div id="commentList" class="scroll" role="region" tabindex="0" aria-label="热门评论列表"></div>`;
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
    const list = $("commentList");
    list.scrollTop = 0;
    $("commentCount").textContent = "";
    const cached = cache.get(key);
    if (!force && cached && performance.now() - cached.at < 300000) return render(cached.items);
    if (song.source === "demo") return render([], "试听曲没有对应的平台评论");
    list.setAttribute("aria-busy", "true");
    list.innerHTML = `<div class="comment-state loading" role="status">${icon("loader-2")}正在查找${names[platform]}热评…</div>`;
    drawer.querySelector('[data-action="refreshComments"]').disabled = true;
    pending = { request: ++serial, key };
    send("comments", { id: songId, platform, request: serial });
  }
  function entry(item, index) {
    // 部分旧热评的时间字段只剩下几千万秒，换算后落在 1971 年。
    const stamp =
      item.time >= Date.UTC(2000, 0, 1) && item.time <= Date.now() ? date.format(item.time) : "";
    const likes = item.likes.toLocaleString("zh-CN");
    const initial = Array.from(item.author)[0] || "听";
    return `<article>
      <span class="comment-avatar tone-${index % 4}" aria-hidden="true">${esc(initial)}</span>
      <div class="comment-meta">
        <b class="ell" dir="auto">${esc(item.author)}</b>
        <span class="comment-likes" aria-label="${likes} 人点赞">${icon("heart")}${likes}</span>
      </div>
      <p dir="auto">${esc(item.text)}</p>
      <time>${stamp}</time>
    </article>`;
  }
  function render(items, error) {
    const list = $("commentList");
    list.setAttribute("aria-busy", "false");
    drawer.querySelector('[data-action="refreshComments"]').disabled = false;
    $("commentCount").textContent = items.length ? items.length + " 条" : "";
    if (items.length) {
      list.innerHTML = items.map(entry).join("");
      return;
    }
    const retry = error && byId.get(songId)?.source !== "demo";
    list.innerHTML = `<div class="comment-state" role="status">${icon("message")}
      <p>${esc(error || "这首歌在" + names[platform] + "暂无热评")}</p>
      ${retry ? '<button data-action="refreshComments">重新加载</button>' : ""}
    </div>`;
  }
  function receive(msg) {
    if (!pending || msg.request !== pending.request || msg.id !== songId || msg.platform !== platform)
      return;
    if (!msg.error) {
      cache.delete(pending.key);
      cache.set(pending.key, { at: performance.now(), items: msg.items });
      if (cache.size > 16) cache.delete(cache.keys().next().value);
    }
    pending = undefined;
    render(msg.items, msg.error);
  }
  function select(source) {
    if (platform === source) return;
    platform = source;
    load();
  }
  return { open, close, sync, select, receive, refresh: () => load(true) };
}
