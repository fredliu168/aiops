// 随身听只维护视图状态。播放、封面、收藏与歌词由完整曲库共用的控制器提供。
function createPortable() {
  const root = $("portable"),
    list = $("podRows"),
    searchBox = $("podSearch"),
    screen = $("podScreen"),
    wheel = $("podWheel"),
    seek = $("podSeek"),
    display = $("podMenu"),
    meter = $("podVolume");
  let tab = "home",
    tracks = [],
    count = 0,
    songId,
    seeking = false,
    volumeTimer;
  let page = "",
    selection = 0,
    items = [];
  const wave = createWaveform($("podWaveform"));

  function compact(value) {
    $("podLibrary").hidden = value;
    root.classList.toggle("compact", value);
    $("collapsePod").setAttribute("aria-expanded", String(!value));
    $(value ? "expandPod" : "collapsePod").focus({ preventScroll: true });
    send("compact", { enabled: value });
    observeArt();
  }
  $("collapsePod").onclick = () => compact(true);
  $("expandPod").onclick = () => compact(false);

  function resetList(next = "home") {
    tab = next;
    searchBox.value = "";
    searchBox.hidden = true;
    $("findPod").innerHTML = icon("search");
    $("findPod").title = "搜索";
    list.scrollTop = 0;
    count = 0;
  }
  function find() {
    if ($("podLibrary").hidden) compact(false);
    searchBox.hidden = false;
    $("findPod").innerHTML = icon("x");
    $("findPod").title = "取消搜索";
    searchBox.focus();
    searchBox.select();
  }
  function selectTab(next) {
    resetList(next);
    renderList();
    observeArt();
  }
  $("findPod").onclick = () => (searchBox.hidden ? find() : selectTab(tab));
  searchBox.oninput = () => {
    list.scrollTop = count = 0;
    renderList();
    observeArt();
  };
  for (const btn of all("#podTabs button")) btn.onclick = () => selectTab(btn.dataset.tab);

  function append() {
    const part = tracks.slice(count, count + 100);
    list.insertAdjacentHTML(
      "beforeend",
      part
        .map((t) => {
          const current = lib.queue.current === t.id;
          return `<div class="pod-row ${current ? "active" : ""}" data-id="${t.id}">
        <button class="pod-song" title="${esc(t.title)} · ${esc(t.artist)}">
          <span class="pod-marker">${current ? icon(status.playing ? "chart-bar" : "player-play-fill") : ""}</span>
          ${art(t)}<b class="ell">${esc(t.title)}</b><span class="ell">${esc(t.artist)}</span>
          <time>${t.duration ? shortTime(t.duration) : "--:--"}</time>
        </button>${love(t.id)}</div>`;
        })
        .join(""),
    );
    count += part.length;
  }
  function renderList() {
    tracks = libraryRows(tab, searchBox.value);
    for (const btn of all("#podTabs button"))
      btn.setAttribute("aria-pressed", String(btn.dataset.tab === tab && !searchBox.value.trim()));
    const top = list.scrollTop,
      n = count;
    list.replaceChildren();
    count = 0;
    if (!tracks.length) {
      const text = searchBox.value.trim()
        ? "没有匹配的歌曲"
        : tab === "liked"
          ? "点歌曲旁的爱心收藏歌曲"
          : tab === "recent"
            ? "最近播放的歌曲会显示在这里"
            : "拖入音乐文件或点上方加号添加";
      list.innerHTML = `<p class="empty">${text}</p>`;
      return;
    }
    do append();
    while (count < n && count < tracks.length);
    list.scrollTop = top;
  }
  list.onscroll = () => {
    popup.hidden = true;
    if (count < tracks.length && list.scrollTop + list.clientHeight > list.scrollHeight - 240) {
      append();
      observeArt();
    }
  };
  list.onclick = (e) => {
    const btn = e.target.closest(".pod-song");
    if (btn)
      play(
        +btn.parentElement.dataset.id,
        tracks.map((t) => t.id),
      );
  };
  list.oncontextmenu = (e) => {
    const row = e.target.closest(".pod-row");
    if (row) more(row.querySelector(".love"), +row.dataset.id);
  };

  function lyrics(html, timed) {
    const area = $("podLines");
    area.hidden = !html;
    area.classList.toggle("timed", !!timed);
    area.innerHTML = html;
    area.scrollTop = 0;
    $("podNow").classList.toggle("with-lyrics", !!html);
  }
  function render() {
    const open = !root.hidden;
    if (open !== lib.portable) {
      root.hidden = !lib.portable;
      drawer.hidden = popup.hidden = true;
      document.body.classList.toggle("portable-mode", lib.portable);
      for (const el of all("aside,header,main,footer")) el.inert = lib.portable;
      if (!lib.portable) {
        if ($("podLibrary").hidden) compact(false);
        songId = undefined;
        list.replaceChildren();
        $("podInfo").replaceChildren();
        lyrics("");
        showMenu("");
        $("openPod").focus({ preventScroll: true });
      }
    }
    if (!lib.portable) return false;
    const song = byId.get(lib.queue.current);
    volume(Math.round(lib.volume * 100), false);
    renderList();
    $("podInfo").innerHTML = song
      ? `${art(song)}<span class="pod-meta"><b class="ell" title="${esc(song.title)}">${esc(song.title)}</b>
        <span class="ell">${esc(song.artist)}</span><span class="ell">${esc(song.album)}</span></span>`
      : lib.songs.length
        ? '<button id="podPick">选择歌曲</button>'
        : '<button data-action="add">添加音乐</button>';
    if ($("podPick")) $("podPick").onclick = () => showMenu("all");
    if (songId !== song?.id) {
      songId = song?.id;
      seeking = false;
      if (song) requestLyrics(song.id);
      else lyrics("");
    }
    wave.refresh(songId);
    if (page) renderMenu();
    update();
    return true;
  }

  function timeline(value, max) {
    slider(seek, value);
    $("podElapsed").textContent = status.loading ? Math.round(value * 100) + "%" : shortTime(value);
    $("podLeft").textContent = status.loading ? "缓存中" : "−" + shortTime(max - value);
  }
  function update() {
    const { playing, loading, progress, duration, position } = status;
    const state = loading ? "loader-2" : playing ? "player-play-fill" : "player-pause-fill";
    if ($("podState").dataset.state !== state) {
      $("podState").dataset.state = state;
      $("podState").innerHTML = icon(state);
      $("podState").classList.toggle("loading", !!loading);
      $("podPlay").title = loading ? "取消缓存" : playing ? "暂停" : "播放";
      const marker = list.querySelector(".active .pod-marker");
      if (marker) marker.innerHTML = icon(playing ? "chart-bar" : "player-play-fill");
    }
    if (!seeking) {
      seek.disabled = $("seek").disabled;
      seek.max = loading ? 1 : duration || 1;
      timeline(loading ? progress : position || 0, duration || 0);
    }
  }
  seek.oninput = () => {
    seeking = true;
    timeline(+seek.value, +seek.max);
  };
  seek.onchange = () => {
    if (seeking && songId === status.id) send("seek", { seconds: +seek.value });
    seeking = false;
  };
  seek.onpointercancel = () => {
    seeking = false;
    update();
  };

  function shortTime(value) {
    return clock(value).replace(/^0/, "");
  }

  // 只画小屏能容纳的五行，大曲库也无需复制整份列表到 DOM。
  function showMenu(name, index = 0) {
    page = name;
    selection = index;
    meter.hidden = true;
    display.hidden = !name;
    $("podNow").hidden = !!name;
    $("podHeading").textContent =
      { main: "主菜单", queue: "播放队列", all: "全部歌曲", liked: "我喜欢", options: "播放设置" }[
        name
      ] || "正在播放";
    renderAnalysis();
    if (name) renderMenu();
    else {
      items = [];
      display.replaceChildren();
      centerLine(false);
      if (lib.portable) observeArt();
    }
  }
  function queue() {
    showMenu("queue", lib.queue.ids.indexOf(songId));
  }
  function renderMenu() {
    if (page === "main") items = ["正在播放", "播放队列", "全部歌曲", "我喜欢", "播放设置"];
    else if (page === "options")
      items = [
        "随机播放　" + (lib.queue.shuffle ? "开" : "关"),
        "循环播放　" + ["关", "列表", "单曲"][lib.queue.repeat],
        "同步歌词　" + (lib.lyrics_by_line ? "逐行" : "逐字"),
        analysis ? "取消 AI 识别" : "AI 识别歌词和节奏",
        lib.dark ? "切换到浅色" : "切换到深色",
        favorites.has(songId) ? "取消喜欢" : "加入我喜欢",
        "关联歌词文件",
        "恢复自动匹配歌词",
      ];
    else items = page === "queue" ? lib.queue.ids : page === "liked" ? lib.favorites : lib.songs;
    drawMenu();
  }
  function drawMenu() {
    selection = Math.max(0, Math.min(items.length - 1, selection));
    const first = Math.max(0, Math.min(items.length - 5, selection - 2));
    display.innerHTML =
      items
        .slice(first, first + 5)
        .map((item, i) => {
          const t = page === "all" ? item : byId.get(item);
          const label = t ? t.title : item;
          return `<button data-choice="${i + first}" class="${i + first === selection ? "selected" : ""}">
        <span class="ell">${esc(label)}</span>${t ? `<small class="ell">${esc(t.artist)}</small>` : page === "main" ? icon("chevron-right") : ""}</button>`;
        })
        .join("") || "<p>暂无歌曲</p>";
  }
  function confirm() {
    if (!page) return queue();
    if (!items.length) return showMenu("");
    if (page === "main") {
      if (selection === 1) return queue();
      return showMenu(["", "queue", "all", "liked", "options"][selection]);
    }
    if (page === "options") {
      const action = [
        "shuffle",
        "repeat",
        "lyricMode",
        "analysis",
        "dark",
        "favorite",
        "linkLyrics",
        "unlinkLyrics",
      ][selection];
      if (action === "analysis") {
        showMenu("");
        return openAnalysis();
      }
      if (["favorite", "linkLyrics", "unlinkLyrics"].includes(action) && !songId)
        return toast("请先选择歌曲");
      send(action, { id: songId });
      if (["dark", "linkLyrics", "unlinkLyrics"].includes(action)) showMenu("");
      return;
    }
    if (page === "queue") play(items[selection]);
    else {
      const ids = page === "liked" ? items : items.map((t) => t.id);
      play(ids[selection], ids);
    }
    showMenu("");
  }
  function back() {
    showMenu(page === "main" ? "" : "main");
  }
  function toggle() {
    if (songId) send("toggle");
    else if (tracks.length)
      play(
        tracks[0].id,
        tracks.map((t) => t.id),
      );
    else showMenu("all");
  }
  display.onclick = (e) => {
    const btn = e.target.closest("[data-choice]");
    if (btn) {
      selection = +btn.dataset.choice;
      confirm();
    }
  };
  $("podBack").onclick = back;
  $("podSelect").onclick = confirm;
  $("podPlay").onclick = toggle;

  function turn(steps) {
    if (page) {
      selection += steps;
      drawMenu();
      return;
    }
    const value = Math.min(100, Math.max(0, Math.round(lib.volume * 100) + steps * 2));
    volume(value);
    meter.hidden = false;
    meter.querySelector("meter").value = value;
    meter.lastElementChild.textContent = value + "%";
    clearTimeout(volumeTimer);
    volumeTimer = setTimeout(() => (meter.hidden = true), 1250);
  }
  // 轮缘滑动与按键共用区域。跨越 ±π 时取最短角度，拖动后忽略合成的点击。
  let drag,
    moved = false;
  wheel.onpointerdown = (e) => {
    moved = false;
    if (e.button || !e.isPrimary || e.target === $("podSelect")) return;
    const r = wheel.getBoundingClientRect();
    const angle = (p) => Math.atan2(p.clientY - r.top - r.height / 2, p.clientX - r.left - r.width / 2);
    drag = { id: e.pointerId, angle, previous: angle(e), delta: 0 };
    e.target.setPointerCapture(e.pointerId);
  };
  wheel.onpointermove = (e) => {
    if (drag?.id !== e.pointerId) return;
    const next = drag.angle(e),
      delta = next - drag.previous;
    drag.previous = next;
    drag.delta += Math.atan2(Math.sin(delta), Math.cos(delta));
    const step = page ? 0.35 : 0.13;
    const steps = Math.trunc(drag.delta / step);
    if (steps) {
      moved = true;
      drag.delta -= steps * step;
      turn(steps);
    }
  };
  wheel.onlostpointercapture = () => {
    drag = null;
  };
  wheel.addEventListener(
    "click",
    (e) => {
      if (moved && e.detail) e.stopPropagation();
      moved = false;
    },
    true,
  );
  let delta = 0;
  function scroll(e) {
    e.preventDefault();
    delta += e.deltaY * (e.deltaMode ? 30 : 1);
    if (Math.abs(delta) >= 12) {
      turn(Math.sign(delta));
      delta = 0;
    }
  }
  wheel.onwheel = display.onwheel = scroll;

  function keydown(e) {
    if ((e.metaKey || e.ctrlKey) && e.key === "f") find();
    else if (e.key === "Escape") {
      if (!popup.hidden) popup.hidden = true;
      else if (page) showMenu("");
      else if ($("podLibrary").hidden) compact(false);
      else if (!searchBox.hidden) selectTab(tab);
      else send("portable");
    } else if (e.target.matches("input") || e.metaKey || e.ctrlKey || e.altKey) return false;
    else if (e.code === "Space") {
      if (!e.repeat) toggle();
    } else if (e.key === "ArrowUp") turn(page ? -1 : 1);
    else if (e.key === "ArrowDown") turn(page ? 1 : -1);
    else if (page && e.key === "Enter") confirm();
    else return false;
    return true;
  }
  function refreshOptions() {
    if (page === "options") renderMenu();
  }
  return { render, update, lyrics, keydown, resetList, refreshOptions, waveform: wave.receive };
}

// 最近 4 秒，每 10ms 一个音量值。波峰和波谷锚定在音频时间轴上。
function createWaveform(canvas) {
  const ctx = canvas.getContext("2d");
  let visible = false,
    track,
    levels = [],
    end = 0,
    cursor = 0,
    frame;

  function draw() {
    if (!visible) return;
    const { width, height } = canvas;
    const mid = height / 2;
    const first = end - levels.length;
    ctx.clearRect(0, 0, width, height);

    function curve(span, scale, opacity, weight) {
      ctx.lineWidth = weight * devicePixelRatio;
      ctx.globalAlpha = opacity;
      ctx.beginPath();
      let x = -span * width / 400;
      let y = mid;
      ctx.moveTo(x, y);
      for (let i = Math.floor((cursor - 400) / span) * span; i <= cursor + span; i += span) {
        let peak = 0;
        let peakAt = i;
        for (let j = i; j < i + span; j++) {
          if (levels[j - first] > peak) {
            peak = levels[j - first];
            peakAt = j;
          }
        }
        // 用峰值所在位置微调波宽，避免相邻两个重音挤成尖角。
        const nextX = width * (1 + ((i + peakAt) / 2 - cursor) / 400);
        const strength = (peak / 44) ** 3;
        const amp = (mid - ctx.lineWidth) * scale * strength / (1 + strength);
        const nextY = mid + (i % (span * 2) ? amp : -amp);
        const handle = (x + nextX) / 2;
        ctx.bezierCurveTo(handle, y, handle, nextY, nextX, nextY);
        x = nextX;
        y = nextY;
      }
      ctx.stroke();
    }
    if (levels.length) curve(19, 0.68, 0.32, 1.35);
    curve(12, 1, levels.length ? 0.96 : 0.22, levels.length ? 2 : 1);
  }
  function receive(msg) {
    if (!visible || msg.id !== track) return;
    cancelAnimationFrame(frame);
    levels = msg.levels.some(Boolean) ? msg.levels : [];
    end = levels.length ? msg.end : 0;
    const start = cursor;
    const at = performance.now();
    // 只在连续播放时补间位置，暂停、跳转和恢复窗口都直接显示最新快照。
    if (!status.playing || reducedMotion.matches || end <= start || end - start > 15) {
      cursor = end;
      draw();
      return;
    }
    function scroll(now) {
      cursor = start + (end - start) * Math.min(1, Math.max(0, (now - at) / 50));
      draw();
      if (cursor < end) frame = requestAnimationFrame(scroll);
    }
    frame = requestAnimationFrame(scroll);
  }
  function refresh(id) {
    if (id !== track) {
      cancelAnimationFrame(frame);
      track = id;
      levels = [];
      end = cursor = 0;
    }
    if (visible) {
      const tint = ctx.createLinearGradient(0, 0, 0, canvas.height);
      tint.addColorStop(0, "#50cafa");
      tint.addColorStop(0.5, getComputedStyle(canvas).color);
      tint.addColorStop(1, "#4fbffc");
      ctx.strokeStyle = tint;
      draw();
    }
  }
  function resize() {
    const width = canvas.clientWidth;
    const height = canvas.clientHeight;
    const active = !document.hidden && width > 0 && height > 0;
    if (visible !== active) {
      visible = active;
      send("watchWaveform", { enabled: active });
    }
    if (!active) {
      cancelAnimationFrame(frame);
      return;
    }
    canvas.width = Math.round(width * devicePixelRatio);
    canvas.height = Math.round(height * devicePixelRatio);
    refresh(track);
  }
  new ResizeObserver(resize).observe(canvas);
  document.addEventListener("visibilitychange", resize);
  return { receive, refresh };
}
