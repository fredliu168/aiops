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
  new ResizeObserver(layoutHeadset).observe($("podHeadset"));

  function compact(value) {
    closeDrawer();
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
      closeDrawer();
      popup.hidden = true;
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

  // 只画小屏能容纳的菜单项，大曲库也无需复制整份列表到 DOM。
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
    display.classList.toggle("main-menu", page === "main");
    if (page === "main") items = ["正在播放", "播放队列", "热门评论", "全部歌曲", "我喜欢", "播放设置"];
    else if (page === "options")
      items = [
        "随机播放　" + (lib.queue.shuffle ? "开" : "关"),
        "循环播放　" + ["关", "列表", "单曲"][lib.queue.repeat],
        "同步歌词　" + (lib.lyrics_by_line ? "逐行" : "逐字"),
        "识别歌词　" + (lib.simplified_lyrics !== false ? "简体" : "原文"),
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
    const size = page === "main" ? 6 : 5;
    const first = Math.max(0, Math.min(items.length - size, selection - 2));
    display.innerHTML =
      items
        .slice(first, first + size)
        .map((item, i) => {
          const t = page === "all" ? item : byId.get(item);
          const label = t ? t.title : item;
          return `<button data-choice="${i + first}" class="${i + first === selection ? "selected" : ""}">
        <span class="ell">${esc(label)}</span>${t ? `<small class="ell">${esc(t.artist)}</small>` : page === "main" ? icon("chevron-right") : ""}</button>`;
        })
        .join("") || "<p>暂无歌曲</p>";
  }
  function confirm(event) {
    if (!page) return queue();
    if (!items.length) return showMenu("");
    if (page === "main") {
      if (selection === 1) return queue();
      if (selection === 2) {
        event?.stopPropagation();
        showMenu("");
        return comments.open(songId);
      }
      return showMenu(["", "queue", "", "all", "liked", "options"][selection]);
    }
    if (page === "options") {
      const action = [
        "shuffle",
        "repeat",
        "lyricMode",
        "simplifiedLyrics",
        "analysis",
        "dark",
        "favorite",
        "linkLyrics",
        "unlinkLyrics",
      ][selection];
      if (action === "simplifiedLyrics")
        return send(action, { enabled: lib.simplified_lyrics === false });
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
      confirm(e);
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
  return { render, update, lyrics, keydown, resetList, refreshOptions };
}

// 用机身宽度做比例尺，插头和自然垂下的线圈随机身缩放。末段接到耳塞分线器。
function layoutHeadset() {
  const headset = $("podHeadset");
  if (!headset.clientWidth) return;
  const pod = $("podFrame").getBoundingClientRect();
  const library = $("podLibrary").getBoundingClientRect();
  const unit = pod.width / 307;
  const width = headset.clientWidth / unit;
  const height = headset.clientHeight / unit;
  const jack = (pod.left + pod.width * 0.81) / unit;
  const top = pod.top / unit;
  const scale = Math.min(0.96, (width - library.right / unit + 4) / 162);
  const x = Math.min(width - 185 * scale, library.right / unit + 36);
  const y = library.bottom / unit - 486 * scale;
  const forkX = x - 125 * scale;
  const forkY = y + 387 * scale;
  headset.setAttribute("viewBox", `0 0 ${width} ${height}`);
  $("podPlug").setAttribute("transform", `translate(${jack} ${top})`);
  $("podBuds").setAttribute("transform", `translate(${x} ${y}) scale(${scale})`);
  $("podLead").setAttribute("d", `M ${jack} ${top - 33}
    c0 -57 100 -44 90 54 c-9 83 -39 110 -8 194 s-15 131 13 207
    c31 86 -104 168 -188 134 c-63 -26 13 -53 106 -19 q59 23 124 12
    C ${jack + 244} ${top + 532} ${forkX - 154} ${forkY - 49} ${forkX} ${forkY}`);
}

// 由低到高的 56 个频带在中心两侧镜像排列。低音共用一个包络，
// 保留中央凹口和两侧的双峰，同时让具体频带决定各自的起伏。
function spectrumHeights(levels) {
  const bass = Math.max(...levels.slice(1, 6));
  const peak = Math.max(...levels);
  const profile = [0, 8, 38, 45, 15, 11, 6];
  return levels.map((level, i) => {
    if (i < profile.length) {
      const energy = 0.64 * bass + 0.24 * level + 0.12 * peak;
      return 6 + profile[i] * Math.min(1, energy / 182) ** 3;
    }
    const strength = Math.min(1, level / 168);
    return 6 + 15 * strength ** 2.5;
  });
}

function createSpectrum(canvas, button) {
  const ctx = canvas.getContext("2d");
  // 两个界面共用画布和音频订阅，各自保留显隐选择。
  const hiddenIn = new Set();
  const outer = 55; // 最低频只在正中央画一次。
  let visible = false,
    track,
    bands = [],
    end = 0,
    last = 0,
    frame,
    tint;

  function setHidden(hidden) {
    canvas.hidden = hidden;
    button.setAttribute("aria-pressed", String(!hidden));
    button.title = hidden ? "显示双峰频谱" : "隐藏双峰频谱";
  }
  button.onclick = () => {
    if (canvas.hidden) hiddenIn.delete(button.parentElement);
    else hiddenIn.add(button.parentElement);
    setHidden(!canvas.hidden);
  };
  button.onkeydown = (event) => {
    if (event.code === "Space" || event.key === "Enter") event.stopPropagation();
  };

  function draw() {
    const { width, height } = canvas;
    const step = (width * 0.975) / (outer * 2);
    const size = Math.min(height * 0.102, step * 0.486);
    const bottom = height * 0.905;
    const unit = height * 0.0098;
    ctx.clearRect(0, 0, width, height);
    ctx.globalAlpha = bands.length ? 0.96 : 0.27;
    ctx.shadowBlur = bands.length ? (lib.dark ? 5 : 2) * devicePixelRatio : 0;
    ctx.fillStyle = tint;
    ctx.beginPath();
    for (let i = -outer; i <= outer; i++) {
      const band = bands[Math.abs(i)];
      const x = width / 2 + i * step;
      const h = band ? Math.max(size, band.value * unit) : size * 0.4;
      ctx.roundRect(x - size / 2, bottom - h, size, h, Math.min(size * 0.36, h / 2));
      if (band && band.dot * unit > h + size * 0.76) {
        const y = bottom - band.dot * unit;
        const r = size * 0.47;
        ctx.moveTo(x + r, y);
        ctx.arc(x, y, r, 0, Math.PI * 2);
      }
    }
    ctx.fill();
  }

  function animate(now) {
    frame = null;
    const dt = Math.max(0, now - last);
    last = now;
    let moving = false;
    for (const band of bands) {
      const diff = band.target - band.value;
      if (Math.abs(diff) < 0.08) band.value = band.target;
      else {
        // 快速起跳、缓慢衰减。按时间补间，在不同刷新率下保持相同速度。
        band.value += diff * (1 - Math.exp(-dt / (diff > 0 ? 30 : 115)));
        moving = true;
      }
      const t = now - band.launch - 85;
      band.dot = band.apex * Math.max(0, 1 - (t / (t < 0 ? 115 : 320)) ** 2);
      if (band.dot) moving = true;
    }
    draw();
    if (moving && status.playing && !reducedMotion.matches) frame = requestAnimationFrame(animate);
  }

  function reset() {
    cancelAnimationFrame(frame);
    frame = null;
    bands = [];
    end = 0;
  }
  function receive(msg) {
    if (!visible || msg.id !== track) return;
    if (!msg.levels.some(Boolean)) {
      reset();
      draw();
      return;
    }
    if (msg.end < end || msg.end - end > 20) reset();
    end = msg.end;
    const now = performance.now();
    const animateBars = status.playing && !reducedMotion.matches;
    const heights = spectrumHeights(msg.levels);
    for (let i = 0; i < heights.length; i++) {
      const target = heights[i];
      const band = (bands[i] ??= { value: target, target: 0, apex: 0, launch: 0, dot: 0 });
      if (!animateBars) {
        band.value = target;
        band.apex = band.dot = 0;
      } else if (target > 14 && target - band.target > 3) {
        // 音头抬起光点。持续的长音不会反复触发。
        band.apex = Math.min(85, target * (i < 5 ? 1.67 : 1.4));
        band.launch = now;
      }
      band.target = target;
    }
    if (!animateBars) {
      cancelAnimationFrame(frame);
      frame = null;
      draw();
    } else if (frame == null) {
      last = now;
      frame = requestAnimationFrame(animate);
    }
  }
  function refresh(id, host = button.parentElement) {
    if (host !== button.parentElement) {
      host.append(button);
      setHidden(hiddenIn.has(host));
    }
    if (id !== track) {
      reset();
      track = id;
    }
    if (!visible) return;
    tint = ctx.createLinearGradient(0, canvas.height * 0.41, 0, canvas.height * 0.905);
    tint.addColorStop(0, lib.dark ? "#ffffff" : "#52c8ff");
    tint.addColorStop(1, lib.dark ? "#a7dbff" : "#0082e9");
    ctx.shadowColor = lib.dark ? "#69beffac" : "#4cb8ff66";
    draw();
  }
  function resize() {
    const width = canvas.clientWidth;
    const height = canvas.clientHeight;
    const active = !canvas.hidden && !document.hidden && width > 0 && height > 0;
    if (visible !== active) {
      visible = active;
      send("watchWaveform", { enabled: active });
    }
    if (!active) {
      reset();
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
