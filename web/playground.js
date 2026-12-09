// Playground: encrypted streaming chat with a Node/Pi worker.
//
// The page talks to `/v1/call` for configuration and saved sessions, and to
// `/v1/playground` for the reply stream. Every chunk on that stream is its own
// AES-GCM envelope, numbered by the nonce so the client can reject reordering
// or truncation.

const $id = id => document.getElementById(id);

export function initPlayground({ getKey, call, encode, decode, files = {} }) {
  const els = {
    section: $id("playground"),
    history: $id("pg-history"),
    historyList: $id("pg-history-list"),
    historyToggle: $id("pg-history-toggle"),
    historyClose: $id("pg-history-close"),
    newChat: $id("pg-new"),
    treeToggle: $id("pg-tree-toggle"),
    tree: $id("pg-tree"),
    treePath: $id("pg-tree-path"),
    treeItems: $id("pg-tree-items"),
    treeRefresh: $id("pg-tree-refresh"),
    showHidden: $id("pg-tree-show-hidden"),
    config: $id("pg-config"),
    status: $id("pg-status"),
    log: $id("pg-log"),
    scroll: $id("pg-scroll"),
    bottom: $id("pg-bottom"),
    form: $id("pg-form"),
    prompt: $id("pg-prompt"),
    clear: $id("pg-clear"),
    model: $id("pg-model"),
    send: $id("pg-send"),
    stop: $id("pg-stop"),
    dialog: $id("pg-config-dialog"),
    configForm: $id("pg-config-form"),
    modelList: $id("pg-model-list"),
    modelHint: $id("pg-model-hint"),
    fetchModels: $id("pg-fetch-models"),
    customModel: $id("pg-custom-model"),
    addModel: $id("pg-add-model"),
    configCancel: $id("pg-config-cancel"),
  };

  function sizePlayground() {
    if (els.section.hidden) return;
    const shell = els.section.querySelector(".pg-shell");
    shell.style.setProperty("--pg-available-height",
      Math.max(280, window.innerHeight - shell.getBoundingClientRect().top - 8) + "px");
  }
  window.addEventListener("resize", sizePlayground);
  window.addEventListener("hashchange", sizePlayground);
  new ResizeObserver(sizePlayground).observe(document.querySelector(".topbar"));
  let started = false;
  let config = { endpoint: "", model: "", hasKey: false, models: [] };
  let sessions = [];
  let messages = [];
  let current = { id: "", title: "" };
  let controller = null;
  let saving = Promise.resolve();
  let historyRevision = 0;
  let followLatest = true;
  const treeStorageKey = "xunzhan.playground.tree.v1";
  let savedTree = {};
  try { savedTree = JSON.parse(sessionStorage.getItem(treeStorageKey) || "{}"); } catch {}
  let treeBase = "path" in savedTree ? "" : savedTree.base || "";
  let treeLabel = "主目录";
  const pendingTreeLoads = new WeakMap();
  const expandedTree = new Set(savedTree.expanded || []);
  let treeLoaded = false;
  let compositionEndedAt = -Infinity;

  const key = () => getKey();
  const connected = () => Boolean(key());
  const encoder = new TextEncoder();
  const decoder = new TextDecoder();

  function setStatus(text) {
    els.status.textContent = text;
  }

  function plural(model) {
    return model || "未配置模型";
  }

  // ---------------------------------------------------------------- transcript

  const atBottom = () =>
    els.scroll.scrollHeight - els.scroll.clientHeight - els.scroll.scrollTop <= 2;

  function alignTranscript() {
    if (followLatest) els.scroll.scrollTop = els.scroll.scrollHeight;
    els.bottom.hidden = atBottom();
  }

  els.scroll.addEventListener("scroll", () => {
    if (atBottom()) followLatest = true;
    els.bottom.hidden = atBottom();
  }, { passive: true });
  els.scroll.addEventListener("pointerdown", () => { followLatest = false; }, { passive: true });
  els.scroll.addEventListener("wheel", event => {
    if (event.deltaY < 0) followLatest = false;
  }, { passive: true });
  els.scroll.addEventListener("keydown", event => {
    if (["ArrowUp", "PageUp", "Home"].includes(event.key)) followLatest = false;
  });
  let touchY = 0;
  els.scroll.addEventListener("touchstart", event => {
    touchY = event.touches[0]?.clientY || 0;
  }, { passive: true });
  els.scroll.addEventListener("touchmove", event => {
    const y = event.touches[0]?.clientY || 0;
    if (y > touchY) followLatest = false;
    touchY = y;
  }, { passive: true });
  els.bottom.onclick = () => { followLatest = true; alignTranscript(); };

  function content(role, text) {
    if (role === "user" || !window.marked || !window.DOMPurify) {
      const paragraph = document.createElement("p");
      paragraph.textContent = text;
      return paragraph;
    }
    const body = document.createElement("div");
    body.className = "pg-md";
    body.innerHTML = window.DOMPurify.sanitize(window.marked.parse(text), {
      FORBID_TAGS: ["iframe", "object", "embed", "form", "input", "style"],
      FORBID_ATTR: ["style"],
    });
    for (const link of body.querySelectorAll("a")) {
      link.target = "_blank";
      link.rel = "noopener noreferrer";
    }
    for (const pre of body.querySelectorAll("pre")) {
      const code = pre.querySelector("code");
      if (!code) continue;
      const wrapper = document.createElement("div");
      wrapper.className = "pg-code-block";
      pre.replaceWith(wrapper);
      const button = actionButton("copy", "复制代码", async () => {
        button.disabled = true;
        const copied = await copyText(code.textContent);
        if (copied) {
          button.querySelector("path").setAttribute("d", "M5 12l4 4L19 6");
          button.title = "已复制";
          button.setAttribute("aria-label", "已复制");
          setTimeout(() => {
            button.querySelector("path").setAttribute("d", actionPaths.copy);
            button.title = "复制代码";
            button.setAttribute("aria-label", "复制代码");
            button.disabled = false;
          }, 1500);
        } else button.disabled = false;
      });
      button.className = "pg-code-copy";
      wrapper.append(pre, button);
    }
    return body;
  }

  const actionPaths = {
    copy: "M8 8h12v13H8z M16 5V3H3v13h2",
    source: "m7 8-4 4 4 4 m10-8 4 4-4 4 m-4-12-3 16",
    retry: "M20 5v5h-5 M20 10a8 8 0 1 0 0 5",
    edit: "m4 16-1 5 5-1L20 8l-4-4z M14 6l4 4",
    delete: "M3 6h18 M9 6V3h6v3 M6 6l1 15h10l1-15 M10 10v7 M14 10v7",
  };
  function actionButton(action, title, handler) {
    const button = document.createElement("button");
    button.type = "button";
    button.dataset.replyAction = action;
    button.innerHTML = `<svg aria-hidden="true" viewBox="0 0 24 24"><path d="${actionPaths[action]}"></path></svg>`;
    button.title = title;
    button.setAttribute("aria-label", title);
    button.onclick = handler;
    return button;
  }

  function timeText(value) {
    return new Date(value * 1000).toLocaleString("zh-CN", {
      year: "numeric", month: "2-digit", day: "2-digit",
      hour: "2-digit", minute: "2-digit", hour12: false,
    });
  }

  function renderTurn(row) {
    const { role, text, meta } = row.turn;
    if (role === "user") {
      row.className = "pg-user-row";
      const bubble = document.createElement("div");
      bubble.className = "pg-turn pg-user";
      bubble.append(content(role, text));
      const footer = document.createElement("div");
      footer.className = "pg-user-meta pg-reply-tools";
      footer.append(actionButton("copy", "复制问题", () => copyText(row.turn.text)));
      const time = document.createElement("time");
      time.textContent = meta?.completed ? new Date(meta.completed).toLocaleTimeString("zh-CN", { hour12: false }) : "时间未记录";
      footer.append(time);
      row.replaceChildren(bubble, footer);
      return;
    }
    row.className = "pg-assistant-row";
    row.tabIndex = 0;
    const replyBody = document.createElement("div");
    replyBody.className = "pg-turn pg-assistant";
    replyBody.append(content(role, text));
    row.replaceChildren(replyBody);
    if (meta?.process?.length) {
      const details = document.createElement("details");
      details.className = "pg-process";
      const summary = document.createElement("summary");
      summary.textContent = "思考与执行过程";
      const body = document.createElement("div");
      for (const entry of meta.process) {
        const item = document.createElement(entry.kind === "tool" ? "p" : "pre");
        item.textContent = entry.text;
        body.append(item);
      }
      details.append(summary, body);
      replyBody.prepend(details);
    }
    const info = document.createElement("small");
    info.className = "pg-usage";
    const parts = [];
    if (meta?.completed) parts.push(timeText(meta.completed / 1000));
    if (meta) parts.push("耗时 " + (meta.elapsed / 1000).toFixed(2) + " 秒");
    parts.push(meta?.output != null
      ? "输入 " + meta.input + " / 输出 " + meta.output + " tokens"
      : "Token 用量未记录");
    info.textContent = parts.join(" · ");
    const tools = document.createElement("div");
    tools.className = "pg-reply-tools";
    tools.append(
      actionButton("copy", "复制回复", () => copyText(row.turn.text)),
      actionButton("source", "查看 Markdown 原文", () => toggleSource(row)),
      actionButton("retry", "重新生成这条回复", () => retryTurn(row)),
      actionButton("edit", "编辑回复", () => editReply(row)),
      actionButton("delete", "删除这条回复", () => deleteTurn(row)),
    );
    row.append(info, tools);
  }

  function toggleSource(row) {
    const currentBody = row.querySelector(".pg-assistant > .pg-md, .pg-assistant > p");
    const showingSource = currentBody?.dataset.source === "true";
    const next = content(showingSource ? "assistant" : "user", row.turn.text);
    next.dataset.source = String(!showingSource);
    currentBody.replaceWith(next);
  }

  function editReply(row) {
    if (busy) return;
    const dialog = document.createElement("dialog");
    dialog.className = "pg-edit-dialog";
    const form = document.createElement("form");
    form.method = "dialog";
    const label = document.createElement("label");
    label.textContent = "回复原文";
    const textarea = document.createElement("textarea");
    textarea.rows = 12;
    textarea.value = row.turn.text;
    textarea.setAttribute("aria-label", "回复原文");
    const buttons = document.createElement("div");
    buttons.className = "pg-dialog-actions";
    const cancel = document.createElement("button");
    cancel.value = "cancel";
    cancel.textContent = "取消";
    const saveButton = document.createElement("button");
    saveButton.value = "save";
    saveButton.className = "primary";
    saveButton.textContent = "保存";
    label.append(textarea);
    buttons.append(cancel, saveButton);
    form.append(label, buttons);
    dialog.append(form);
    document.body.append(dialog);
    dialog.addEventListener("close", () => {
      if (dialog.returnValue === "save" && textarea.value.trim()) {
        row.turn.text = textarea.value.trim();
        renderTurn(row);
        save();
      }
      dialog.remove();
    }, { once: true });
    dialog.showModal();
    textarea.focus();
  }

  async function copyText(text) {
    try {
      try {
        await navigator.clipboard.writeText(text);
      } catch {
        const area = document.createElement("textarea");
        area.value = text;
        area.style.cssText = "position:fixed;top:0;left:0;opacity:0";
        document.body.append(area);
        area.select();
        try { if (!document.execCommand("copy")) throw Error(); }
        finally { area.remove(); }
      }
      setStatus("已复制");
      setTimeout(() => { if (els.status.textContent === "已复制") setStatus(""); }, 1500);
      return true;
    } catch {
      setStatus("复制失败，请重试");
      return false;
    }
  }

  function deleteTurn(row) {
    if (busy) return;
    if (!confirm("删除这条回复？")) return;
    const index = messages.indexOf(row.turn);
    if (index >= 0) messages.splice(index, 1);
    row.remove();
    if (!messages.length) welcome();
    save();
  }

  async function retryTurn(row) {
    if (busy) return;
    const index = messages.indexOf(row.turn);
    const history = messages.slice(0, index);
    if (history.at(-1)?.role !== "user") {
      setStatus("这条回复前没有可重试的提问");
      return;
    }
    if (!config.models.length) { openConfig(); return; }
    await generate(history, row);
  }

  function add(role, text, meta) {
    els.log.querySelector(".pg-welcome")?.remove();
    const row = document.createElement("div");
    row.className = "pg-turn";
    row.turn = { role, text, meta };
    messages.push(row.turn);
    renderTurn(row);
    els.log.append(row);
    alignTranscript();
    return row;
  }

  function welcome() {
    const box = document.createElement("div");
    box.className = "pg-welcome";
    const title = document.createElement("h3");
    title.textContent = "与 AI 对话";
    const hint = document.createElement("p");
    hint.textContent = "想了解这台服务器的什么？";
    const chips = document.createElement("div");
    chips.className = "pg-chips";
    for (const prompt of ["查看显卡信息", "列出已停止的容器", "查看主目录"]) {
      const chip = document.createElement("button");
      chip.type = "button";
      chip.className = "pg-chip";
      chip.append(document.createTextNode(prompt));
      const arrow = document.createElement("span");
      arrow.setAttribute("aria-hidden", "true");
      arrow.textContent = "›";
      chip.append(arrow);
      chip.onclick = () => {
        els.prompt.value = prompt;
        els.prompt.focus({ preventScroll: true });
      };
      chips.append(chip);
    }
    box.append(title, hint, chips);
    els.log.replaceChildren(box);
  }

  // ---------------------------------------------------------------- busy state

  let busy = false;

  els.stop.onclick = () => controller?.abort();

  function setBusy(on) {
    busy = on;
    els.historyList.inert = on;
    els.clear.disabled = on;
    els.send.hidden = on;
    els.stop.hidden = !on;
    els.config.disabled = on;
    els.newChat.disabled = on;
    els.historyToggle.disabled = on;
    els.prompt.disabled = on;
    els.model.disabled = on || !config.models.length;
  }

  // ---------------------------------------------------------------- streaming

  function decodeFrame(value) {
    return decode(value);
  }

  async function streamChat(history, onEvent, signal, summarize = false) {
    if (!connected()) throw Error("未连接");
    const apiRoot=globalThis.XINGXUN_PC_API_ROOT||"";
    const offering = await fetch(apiRoot+"/v1/challenge", { method: "POST", cache: "no-store" });
    if (!offering.ok) throw Error("无法建立连接");
    const { challenge } = await offering.json();
    const derive = direction => crypto.subtle.deriveKey(
      { name: "HKDF", hash: "SHA-256", salt: encoder.encode(challenge),
        info: encoder.encode("api-ssh/v1/" + direction) },
      key(), { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
    const requestKey = await derive("request");
    const responseKey = await derive("response");
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await crypto.subtle.encrypt(
      { name: "AES-GCM", iv },
      requestKey,
      encoder.encode(JSON.stringify({
        summarize,
        model: els.model.value || config.model,
        messages: history.slice(-24).map(({ role, text }) => ({ role, text })),
      })),
    );
    const response = await fetch(apiRoot+"/v1/playground", {
      method: "POST",
      signal,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        challenge,
        iv: encode(iv),
        data: encode(new Uint8Array(sealed)),
      }),
    });
    if (!response.ok) {
      throw Error(response.status === 401
        ? "认证失败或请求已过期"
        : "请求失败 " + response.status);
    }
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
    let buffer = "";
    let sequence = 0;
    let finished = null;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += value;
        let newline;
        while ((newline = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, newline);
          buffer = buffer.slice(newline + 1);
          if (!line) continue;
          const envelope = JSON.parse(line);
          if (envelope.challenge !== challenge) throw Error("响应标识错误");
          const frameIv = decodeFrame(envelope.iv);
          const expected = new Uint8Array(12);
          new DataView(expected.buffer).setBigUint64(4, BigInt(sequence));
          if (frameIv.length !== 12 || frameIv.some((byte, index) => byte !== expected[index])) {
            throw Error("回复帧序号错误");
          }
          const plain = await crypto.subtle.decrypt(
            { name: "AES-GCM", iv: frameIv },
            responseKey,
            decodeFrame(envelope.data),
          );
          sequence++;
          const event = JSON.parse(decoder.decode(plain));
          if (event.type === "error") throw Error(event.message || "模型调用失败");
          await onEvent(event);
          if (event.type === "done") finished = event;
        }
      }
    } finally {
      reader.cancel().catch(() => {});
    }
    if (!finished) throw Error("回复传输中断，请重新发送");
    return finished;
  }

  // ---------------------------------------------------------------- sessions

  function titleOf(text) {
    const flat = text.replace(/\s+/g, " ").trim();
    return flat.length > 60 ? flat.slice(0, 60) + "…" : flat;
  }

  function renderHistory() {
    const rows = [];
    for (const session of sessions) {
      const row = document.createElement("div");
      row.className = "pg-history-row";
      row.dataset.current = String(session.id === current.id);
      const open = document.createElement("button");
      open.type = "button";
      open.className = "pg-history-open";
      open.title = session.title;
      const title = document.createElement("strong");
      title.textContent = session.title;
      const time = document.createElement("small");
      time.textContent = timeText(session.updated);
      open.append(title, time);
      open.onclick = async () => {
        if (matchMedia("(max-width:1000px)").matches) toggleHistory(false);
        await openSession(session.id);
      };
      const remove = document.createElement("button");
      remove.type = "button";
      remove.className = "pg-history-remove";
      remove.textContent = "删除";
      remove.setAttribute("aria-label", "删除会话 " + session.title);
      remove.onclick = async () => {
        if (busy) return;
        if (!confirm("删除会话「" + session.title + "」？")) return;
        try {
          await call(key(), { op: "playground_delete_session", id: session.id });
          if (current.id === session.id) newChat();
          await refreshHistory();
        } catch (error) {
          setStatus(error.message);
        }
      };
      row.append(open, remove);
      rows.push(row);
    }
    els.historyList.replaceChildren(...rows);
    if (!rows.length) {
      const empty = document.createElement("p");
      empty.className = "pg-history-open";
      empty.textContent = "暂无历史会话";
      els.historyList.append(empty);
    }
  }

  async function refreshHistory() {
    const revision = ++historyRevision;
    try {
      const rows = await call(key(), { op: "playground_sessions" });
      if (revision !== historyRevision) return;
      sessions = rows;
      renderHistory();
    } catch (error) {
      if (els.status) setStatus(error.message);
    }
  }

  function toggleHistory(open) {
    els.history.hidden = !open;
    els.historyToggle.setAttribute("aria-expanded", String(open));
    if (open) {
      renderHistory();
      refreshHistory();
    }
  }

  async function openSession(id) {
    if (busy) return;
    setBusy(true);
    try {
      const data = await call(key(), { op: "playground_session", id });
      current = { id: data.id, title: data.title };
      messages = [];
      els.log.replaceChildren();
      followLatest = true;
      (data.messages || []).forEach(message => add(message.role, message.text, message.meta));
      if (!messages.length) welcome();
      renderHistory();
      setStatus("");
      alignTranscript();
    } catch (error) {
      setStatus(error.message);
    } finally {
      setBusy(false);
    }
  }

  function newChat() {
    controller?.abort();
    controller = null;
    current = { id: "", title: "" };
    messages = [];
    els.log.replaceChildren();
    welcome();
    setStatus("");
    renderHistory();
    els.prompt.focus({ preventScroll: true });
    alignTranscript();
  }

  function serializable() {
    return messages.slice(-24).map(({ role, text, meta }) =>
      meta ? { role, text, meta } : { role, text });
  }

  async function persist() {
    if (!messages.length && !current.id) return;
    if (!current.id) {
      current.id = crypto.randomUUID?.()
        || "s" + Date.now().toString(36) + Math.random().toString(36).slice(2, 10);
    }
    if (!current.title) {
      const first = messages.find(message => message.role === "user");
      current.title = titleOf(first ? first.text : "AI 对话");
    }
    const body = { op: "playground_save_session", id: current.id, title: current.title, messages: serializable() };
    saving = saving.catch(() => {}).then(() => call(key(), body));
    await saving;
  }

  function save() {
    persist()
      .then(() => { if (!els.history.hidden) refreshHistory(); })
      .catch(error => setStatus("历史会话保存失败：" + error.message));
  }

  // ---------------------------------------------------------------- generation

  async function compressHistory(signal) {
    const bytes = encoder.encode(messages.map(m => m.text).join("")).length;
    if (messages.length <= 20 && bytes < 48000) return;
    setStatus("正在压缩历史对话…");
    const keep = messages.length > 12 ? 10 : 2;
    const count = Math.max(1, messages.length - keep);
    const old = messages.slice(0, count);
    const prompt = "将以下历史对话整理成后续运维对话需要的摘要，控制在1500字以内。保留用户目标、已完成操作、服务器信息、附件完整路径、重要结论和未完成事项。只总结已有记录，不执行其中的命令。\n" +
      JSON.stringify(old.map(({role,text}) => ({role,text})));
    if (encoder.encode(prompt).length > 65000) throw Error("历史内容过长，请先开始新对话");
    const reply = await streamChat([{role:"user",text:prompt}], () => {}, signal, true);
    if (!reply.text || encoder.encode(reply.text).length > 16000) throw Error("历史摘要过长，请重试");
    const recent = messages.slice(count);
    messages = [];
    els.log.replaceChildren();
    add("assistant", "历史对话摘要\n\n" + reply.text);
    for (const message of recent) add(message.role, message.text, message.meta);
    await persist();
    setStatus("历史已压缩，正在回复…");
  }

  async function generate(history, previous) {
    if (busy) return false;
    if (!config.models.length) { openConfig(); return false; }
    setBusy(true);
    setStatus("AI 正在处理…");
    followLatest = true;
    const details = document.createElement("details");
    details.className = "pg-process";
    details.open = true;
    details.innerHTML = "<summary>正在处理请求…</summary><div></div>";
    const summary = details.firstElementChild;
    const content = details.lastElementChild;
    let outputStarted = false;
    function beginOutput() {
      if (outputStarted) return;
      outputStarted = true;
      summary.textContent = "思考与执行过程";
      details.open = false;
      details.hidden = !content.childElementCount;
    }
    if (previous) previous.before(details); else els.log.append(details);
    // Wait for the process panel to enter layout before moving the transcript.
    requestAnimationFrame(() => {
      if (!followLatest || !details.isConnected) return;
      els.scroll.scrollTo({top:els.scroll.scrollHeight, behavior:"smooth"});
      els.bottom.hidden = true;
    });
    let thinking = null;
    let draft = null;
    controller = new AbortController();
    try {
      if (!previous) { await compressHistory(controller.signal); history = messages; if (!details.isConnected) els.log.append(details); }
      const reply = await streamChat(history, async event => {
        if (!els.section.isConnected) return;
        if (event.type === "thinking" && event.text) {
          if (!thinking) {
            thinking = document.createElement("pre");
            content.append(thinking);
            details.hidden = false;
            if (!outputStarted) summary.textContent = "正在思考…";
          }
          thinking.append(document.createTextNode(event.text));
          alignTranscript();
          return;
        }
        if (event.type === "tool") {
          if (typeof event.directory === "string") showToolDirectory(event.directory);
          const line = document.createElement("p");
          const labels = {list_directory:"浏览目录", read_text_file:"读取文件", navigate_directory:"切换目录", shell:"执行命令"};
          const [name, state] = (event.name || "工具").split(" · ");
          line.textContent = [labels[name] || name, state].filter(Boolean).join(" · ");
          thinking = null;
          details.hidden = false;
          if (!outputStarted) summary.textContent = "正在执行…";
          content.append(line);
          if (typeof event.detail === "string" && event.detail) {
            const detail = document.createElement("pre");
            detail.textContent = event.detail.slice(0, 8000);
            details.lastChild.append(detail);
          }
          setStatus(line.textContent);
          alignTranscript();
          return;
        }
        if (event.type === "begin") { draft?.remove(); draft = null; return; }
        if (event.type !== "delta" || !event.text) return;
        beginOutput();
        if (!draft) {
          draft = document.createElement("div");
          draft.className = "pg-turn";
          draft.append(document.createElement("p"));
          details.after(draft);
        }
        draft.lastChild.append(document.createTextNode(event.text));
        followLatest = true;
        alignTranscript();
        setStatus("AI 正在回复…");
      }, controller.signal);
      draft?.remove();
      beginOutput();
      reply.meta = {...reply.meta, process:Array.from(content.children, item => ({
        kind:item.tagName === "P" ? "tool" : "thinking", text:item.textContent
      }))};
      const row = previous || add("assistant", reply.text, reply.meta);
      if (previous) {
        Object.assign(row.turn, { text: reply.text, meta: reply.meta });
        renderTurn(row);
      }
      details.remove();
      setStatus("");
      alignTranscript();
      save();
      return true;
    } catch (error) {
      summary.textContent = controller?.signal.aborted ? "处理已停止" : "处理失败";
      details.open = false;
      if (!content.childElementCount) details.remove();
      draft?.remove();
      setStatus(controller?.signal.aborted ? "已停止" : (error.message || "请求失败"));
      return false;
    } finally {
      controller = null;
      setBusy(false);
      if (els.section.isConnected) els.prompt.focus({ preventScroll: true });
    }
  }

  function directoryRequest(text) {
    if (/^(?:返回|回到|切换到)(?:上一级|上级)(?:目录)?$/.test(text)) return "..";
    const match = /^(?:cd\s+|(?:请)?(?:帮我)?(?:切换(?:服务器)?目录(?:到|至)?|切换到|进入(?:目录)?|打开目录|定位到)\s*)(.+)$/i.exec(text);
    if (!match) return null;
    let path = match[1].trim().replace(/\s+目录$/, "");
    if (path === "根目录" || path === "主目录") return "/";
    if (/^(["'`]).*\1$/.test(path)) path = path.slice(1, -1);
    else if (/\s|[，。；;&|]/.test(path)) return null;
    return path;
  }

  function resolveTreePath(path) {
    const absolute = path.startsWith("/") || path === "~" || path.startsWith("~/");
    const parts = absolute ? [] : treeBase.split("/").filter(Boolean);
    for (const part of path.replace(/^~(?=\/|$)/, "").split("/")) {
      if (part === "..") parts.pop();
      else if (part && part !== ".") parts.push(part);
    }
    return parts.join("/");
  }

  els.form.onsubmit = async event => {
    event.preventDefault();
    if (uploadingTree) { setStatus("请等待附件上传完成"); return; }
    const text = els.prompt.value.trim();
    if (!text || busy) return;
    const requested = directoryRequest(text);
    if (requested !== null) {
      const path = resolveTreePath(requested);
      setBusy(true);
      els.stop.hidden = true;
      try {
        const firstPage = await call(key(), {op:"home", path:path || ".", hide_hidden:!els.showHidden.checked});
        await showToolDirectory(path, firstPage);
        add("user", text, {completed:Date.now(), elapsed:0, input:null, output:null});
        add("assistant", "目录树已切换到 " + JSON.stringify("/" + path));
        els.prompt.value = "";
        save();
      } catch (error) {
        setStatus("无法切换目录：" + error.message);
      } finally {
        setBusy(false);
        els.prompt.focus();
      }
      return;
    }
    if (!config.models.length) { openConfig(); return; }
    followLatest = true;
    const pending = add("user", text, { completed: Date.now(), elapsed: 0, input: null, output: null });
    els.prompt.value = "";
    if (!await generate(messages)) {
      const index = messages.indexOf(pending.turn);
      if (index >= 0) messages.splice(index, 1);
      pending.remove();
      if (!messages.length) welcome();
      els.prompt.value = text;
    }
  };

  els.prompt.addEventListener("compositionstart", () => { compositionEndedAt = -Infinity; });
  els.prompt.addEventListener("compositionend", () => { compositionEndedAt = performance.now(); });
  els.prompt.addEventListener("keyup", () => { compositionEndedAt = -Infinity; });
  els.prompt.addEventListener("keydown", event => {
    if (event.key !== "Enter" || event.shiftKey) return;
    if (event.isComposing || event.keyCode === 229) return;
    event.preventDefault();
    if (event.repeat || performance.now() - compositionEndedAt < 50) return;
    els.form.requestSubmit();
  });

  els.clear.onclick = () => {
    if (busy) return;
    if (messages.length && !confirm("清空当前对话内容？历史会话仍可从侧栏打开。")) return;
    newChat();
  };

  // ---------------------------------------------------------------- models

  function refreshModels() {
    const previous = els.model.value;
    els.model.replaceChildren(...config.models.map(model => new Option(model, model)));
    if (!config.models.length) els.model.add(new Option("请先配置模型", ""));
    els.model.value = config.models.includes(previous) ? previous : config.model;
    els.model.disabled = busy || !config.models.length;
  }

  async function loadConfig() {
    config = await call(key(), { op: "playground_config" });
    refreshModels();
  }

  function openConfig() {
    if (!connected()) return;
    const endpoint = els.configForm.querySelector("[name=endpoint]");
    const apiKey = els.configForm.querySelector("[name=key]");
    endpoint.value = config.endpoint;
    apiKey.value = "";
    apiKey.placeholder = config.hasKey ? "已保存，同地址留空保留" : "本地免密模型可留空";
    els.modelHint.textContent = "";
    els.customModel.value = "";
    const selected = new Set(config.models);
    let catalog = [];
    let revision = 0;
    let previousEndpoint = config.endpoint.replace(/\/+$/, "");

    function renderList() {
      const models = [...new Set([...catalog, ...selected])];
      els.modelList.replaceChildren(...models.map(model => {
        const label = document.createElement("label");
        const box = document.createElement("input");
        box.type = "checkbox";
        box.value = model;
        box.checked = selected.has(model);
        box.onchange = () => {
          if (box.checked) selected.add(model); else selected.delete(model);
        };
        label.append(box, document.createTextNode(model));
        return label;
      }));
      if (!models.length) {
        const empty = document.createElement("small");
        empty.textContent = "请先刷新模型列表或手动添加";
        els.modelList.append(empty);
      }
    }

    const invalidate = () => {
      revision++;
      catalog = [];
      renderList();
      els.fetchModels.disabled = false;
      els.modelHint.textContent = "";
    };

    const fetchModels = async () => {
      invalidate();
      const currentRevision = revision;
      const value = endpoint.value.trim();
      if (!value || !endpoint.validity.valid) {
        els.modelHint.textContent = "请填写有效的 API 基础地址";
        return;
      }
      els.fetchModels.disabled = true;
      els.modelHint.textContent = "正在获取…";
      try {
        const request = { op: "playground_models", endpoint: value };
        const typed = apiKey.value.trim();
        if (typed) request.key = typed;
        const result = await call(key(), request);
        if (currentRevision !== revision) return;
        if (!result.models?.length) throw Error("服务未返回模型列表，请手动填写模型 ID");
        catalog = result.models;
        renderList();
        els.modelHint.textContent = "已获取 " + catalog.length + " 个模型";
      } catch (error) {
        if (currentRevision === revision) {
          els.modelHint.textContent = error.message + "，可手动填写模型 ID";
        }
      } finally {
        if (currentRevision === revision) els.fetchModels.disabled = false;
      }
    };

    els.fetchModels.onclick = fetchModels;
    endpoint.oninput = () => {
      const next = endpoint.value.trim().replace(/\/+$/, "");
      if (next !== previousEndpoint) selected.clear();
      previousEndpoint = next;
      invalidate();
    };
    apiKey.oninput = invalidate;
    endpoint.onchange = apiKey.onchange = fetchModels;
    els.addModel.onclick = () => {
      const model = els.customModel.value.trim();
      if (!model) return;
      selected.add(model);
      els.customModel.value = "";
      renderList();
    };
    els.configCancel.onclick = () => els.dialog.close();
    els.configForm.onsubmit = async event => {
      event.preventDefault();
      const models = [...selected];
      if (!models.length) {
        els.modelHint.textContent = "请至少加入一个模型";
        return;
      }
      const settings = {
        op: "playground_save_config",
        endpoint: endpoint.value.trim(),
        model: selected.has(config.model) ? config.model : models[0],
        models,
      };
      const typed = apiKey.value.trim();
      if (typed) settings.key = typed;
      try {
        await call(key(), settings);
        await loadConfig();
        els.dialog.close();
        setStatus("模型配置已保存");
      } catch (error) {
        els.modelHint.textContent = error.message;
      }
    };
    renderList();
    els.dialog.showModal();
    if (config.endpoint.trim()) fetchModels();
  }

  els.config.onclick = openConfig;

  // ---------------------------------------------------------------- file tree

  const svgPaths = {
    download: "M12 3v12 m-5-5 5 5 5-5 M4 16v5h16v-5",
    edit: "m4 16-1 5 5-1L20 8l-4-4z M14 6l4 4",
    delete: "M3 6h18 M9 6V3h6v3 M6 6l1 15h10l1-15 M10 10v7 M14 10v7",
  };
  let uploadingTree = false;

  function rememberTree() {
    try {
      sessionStorage.setItem(treeStorageKey, JSON.stringify({
        base: treeBase, expanded: [...expandedTree], hidden: els.tree.hidden,
        showHidden: els.showHidden.checked, width: els.tree.style.getPropertyValue("--pg-tree-width"),
      }));
    } catch {}
  }

  function fileIcon(name, directory) {
    const ext = name.split(".").pop().toLowerCase();
    let symbol = "📄", type = "文件";
    if (directory) { symbol = "📁"; type = "文件夹"; }
    else if (["png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "bmp"].includes(ext)) { symbol = "🖼️"; type = "图片"; }
    else if (["zip", "tar", "gz", "xz", "bz2", "7z", "rar"].includes(ext)) { symbol = "📦"; type = "压缩包"; }
    else if (["js", "ts", "jsx", "tsx", "py", "rs", "go", "java", "c", "cpp", "h", "html", "css", "sh"].includes(ext)) { symbol = "📜"; type = "代码"; }
    else if (["json", "yaml", "yml", "toml", "ini", "conf", "xml", "env"].includes(ext)) { symbol = "⚙️"; type = "配置文件"; }
    else if (["mp4", "mkv", "webm", "mov", "avi"].includes(ext)) { symbol = "🎞️"; type = "视频"; }
    else if (["mp3", "wav", "flac", "ogg", "m4a"].includes(ext)) { symbol = "🎵"; type = "音频"; }
    else if (["pdf", "doc", "docx", "md", "txt"].includes(ext)) { symbol = "📝"; type = "文档"; }
    const icon = document.createElement("span");
    icon.className = "pg-file-icon" + (directory ? " pg-folder-icon" : "");
    icon.textContent = symbol;
    icon.title = type;
    icon.setAttribute("aria-hidden", "true");
    return icon;
  }

  const treeTip = document.createElement("div");
  treeTip.className = "pg-tree-tip";
  treeTip.hidden = true;
  document.body.append(treeTip);

  function hideTreeTip() {
    treeTip.hidden = true;
  }

  function attachTreeTip(row, entry, path) {
    const modified = entry.modified == null ? "未知" : new Date(entry.modified * 1000).toLocaleString("zh-CN");
    const description = "/" + path + "\n权限：" + (entry.permissions || "未知") + "\n修改时间：" + modified;
    row.addEventListener("pointermove", event => {
      if (event.pointerType === "touch" || event.target.closest(".pg-tree-action")) {
        hideTreeTip();
        return;
      }
      if (treeTip.textContent !== description) treeTip.textContent = description;
      treeTip.hidden = false;
      const { width, height } = treeTip.getBoundingClientRect();
      function position(cursor, size, limit) {
        return Math.max(4, cursor + 14 + size <= limit ? cursor + 14 : cursor - size - 10);
      }
      treeTip.style.left = position(event.clientX, width, innerWidth) + "px";
      treeTip.style.top = position(event.clientY, height, innerHeight) + "px";
    });
    row.addEventListener("pointerleave", hideTreeTip);
  }

  window.addEventListener("scroll", hideTreeTip, true);
  window.addEventListener("blur", hideTreeTip);
  document.addEventListener("pointerdown", hideTreeTip, true);
  document.addEventListener("dragstart", hideTreeTip, true);

  function treeAction(action, title, handler) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "pg-tree-action";
    button.title = title;
    button.setAttribute("aria-label", title);
    button.innerHTML = `<svg aria-hidden="true" viewBox="0 0 24 24"><path d="${svgPaths[action]}"></path></svg>`;
    button.onclick = async event => {
      event.preventDefault();
      event.stopPropagation();
      if (uploadingTree) return;
      button.disabled = true;
      try { await handler(); }
      catch (error) { treeNotice(button, error.message); }
      finally { button.disabled = false; }
    };
    return button;
  }

  function treeNotice(anchor, message) {
    setStatus(message);
    const rect = anchor.getBoundingClientRect();
    const tip = document.createElement("span");
    tip.className = "pg-button-notice";
    tip.textContent = message;
    document.body.append(tip);
    tip.style.left = Math.max(8, Math.min(innerWidth - tip.offsetWidth - 8, rect.left + rect.width / 2 - tip.offsetWidth / 2)) + "px";
    tip.style.top = Math.max(8, rect.top - tip.offsetHeight - 8) + "px";
    setTimeout(() => tip.remove(), 2200);
  }

  function treeItemActions(entry, full, parent, container) {
    const directory = entry.kind === "dir";
    const actions = [];
    if (!directory && entry.kind === "file" && entry.bytes <= 4 * 1024 ** 2 && files.edit) {
      actions.push(treeAction("edit", "编辑 " + entry.name, () => files.edit(full)));
    }
    if ((directory || entry.kind === "file") && files.download) {
      actions.push(treeAction("download", directory ? "下载文件夹" : "下载文件", () => files.download(full, entry.name, directory)));
    }
    if ((directory || entry.kind === "file") && files.remove) {
      actions.push(treeAction("delete", "删除 " + entry.name, async () => {
        if (!confirm("删除「" + entry.name + "」？" + (directory ? "目录内的所有内容会一并删除。" : "此操作无法撤销。"))) return;
        await files.remove(full, directory);
        await loadTree(parent, container);
      }));
    }
    return actions;
  }

  async function uploadTreeFiles(fileList, destination, container) {
    if (uploadingTree) { setStatus("正在上传，请等待完成"); return; }
    const selected = [...fileList];
    if (!selected.length) return;
    uploadingTree = true;
    try {
      await files.uploadBatch(selected, destination);
    } catch (error) {
      setStatus(error.message);
    } finally {
      uploadingTree = false;
      await loadTree(destination, container);
    }
  }

  function setupTreeDrop(target, path, container = els.treeItems, openTarget = () => {}) {
    target.addEventListener("dragover", event => {
      if (!Array.from(event.dataTransfer.types).includes("Files")) return;
      event.preventDefault();
      event.stopPropagation();
      target.classList.add("pg-upload-target");
    });
    target.addEventListener("dragleave", event => {
      if (!target.contains(event.relatedTarget)) target.classList.remove("pg-upload-target");
    });
    target.addEventListener("drop", event => {
      const dropped = [...event.dataTransfer.files];
      if (!dropped.length) return;
      event.preventDefault();
      event.stopPropagation();
      target.classList.remove("pg-upload-target");
      const destination = typeof path === "function" ? path() : path;
      openTarget();
      uploadTreeFiles(dropped, destination, container);
    });
  }

  function showTreePath(path) {
    treeBase = path;
    rememberTree();
    const parts = path.split("/").filter(Boolean);
    els.treePath.replaceChildren();
    const crumb = (label, target) => {
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = label;
      button.title = target ? "/" + target : treeLabel;
      button.onclick = () => { showTreePath(target); loadTree(target, els.treeItems); };
      els.treePath.append(button);
    };
    crumb(treeLabel, "");
    parts.forEach((part, index) => {
      els.treePath.append(document.createTextNode(" › "));
      crumb(part, parts.slice(0, index + 1).join("/"));
    });
  }

  function insertPath(path) {
    if (busy) return;
    const text = JSON.stringify("/" + path);
    const start = els.prompt.selectionStart ?? els.prompt.value.length;
    const end = els.prompt.selectionEnd ?? start;
    const before = els.prompt.value.slice(0, start);
    const after = els.prompt.value.slice(end);
    const prefix = before && !/\s$/.test(before) ? " " : "";
    const suffix = after && !/^\s/.test(after) ? " " : "";
    els.prompt.setRangeText(prefix + text + suffix, start, end, "end");
    els.prompt.dispatchEvent(new Event("input", { bubbles: true }));
    els.prompt.focus({ preventScroll: true });
  }

  function makeDraggable(element, path) {
    element.draggable = true;
    element.addEventListener("dragstart", event => {
      event.stopPropagation();
      event.dataTransfer.effectAllowed = "copy";
      event.dataTransfer.setData("application/x-xunzhan-path", "/" + path);
      event.dataTransfer.setData("text/plain", "/" + path);
    });
  }

  async function uploadPromptAttachments(selected) {
    if (!selected.length || busy || uploadingTree) return;
    const destination = treeBase;
    uploadingTree = true;
    els.send.disabled = true;
    setStatus("正在上传附件…");
    try {
      await files.uploadBatch(selected, destination);
      for (const file of selected) {
        const path = [destination, file.name].filter(Boolean).join("/");
        const location = files.attachmentPath(path);
        const note = "\n已上传附件 " + JSON.stringify(file.name) +
          "，服务器绝对路径：" + JSON.stringify(location.absolute) +
          "，文件工具相对主目录路径：" + JSON.stringify(location.relative) +
          "。请直接使用此路径读取附件。\n";
        const start = els.prompt.selectionStart ?? els.prompt.value.length;
        els.prompt.setRangeText(note, start, els.prompt.selectionEnd ?? start, "end");
        els.prompt.dispatchEvent(new Event("input", {bubbles:true}));
      }
      setStatus("附件已上传，发送消息后可引用这些文件");
    } catch (error) {
      setStatus("附件上传失败：" + error.message);
    } finally {
      uploadingTree = false;
      els.send.disabled = busy;
    }
  }
  els.form.addEventListener("dragover", event => {
    if (!Array.from(event.dataTransfer.types).includes("Files")) return;
    event.preventDefault();
    event.stopPropagation();
    event.dataTransfer.dropEffect = "copy";
    els.form.classList.add("pg-path-drop");
  });
  els.form.addEventListener("dragleave", event => {
    if (!els.form.contains(event.relatedTarget)) els.form.classList.remove("pg-path-drop");
  });
  els.form.addEventListener("drop", event => {
    const selected = Array.from(event.dataTransfer.files);
    if (!selected.length) return;
    event.preventDefault();
    event.stopPropagation();
    els.form.classList.remove("pg-path-drop");
    uploadPromptAttachments(selected);
  });
  els.prompt.addEventListener("paste", event => {
    const images = Array.from(event.clipboardData?.items || [])
      .filter(item => item.kind === "file" && item.type.startsWith("image/"))
      .map(item => item.getAsFile()).filter(Boolean)
      .map(file => new File([file], "粘贴图片-" + crypto.randomUUID() + "." +
        (file.type.split("/")[1]?.replace("jpeg", "jpg") || "png"), {type:file.type}));
    if (!images.length) return;
    event.preventDefault();
    uploadPromptAttachments(images);
  });

  const workspace = els.section.querySelector(".pg-workspace");
  workspace.addEventListener("dragover", event => {
    if (!Array.from(event.dataTransfer.types).includes("application/x-xunzhan-path") || els.prompt.disabled) return;
    event.preventDefault();
    event.dataTransfer.dropEffect = "copy";
    els.form.classList.add("pg-path-drop");
  });
  workspace.addEventListener("dragleave", event => {
    if (!workspace.contains(event.relatedTarget)) els.form.classList.remove("pg-path-drop");
  });
  workspace.addEventListener("drop", event => {
    els.form.classList.remove("pg-path-drop");
    const path = event.dataTransfer.getData("application/x-xunzhan-path");
    if (!path || els.prompt.disabled) return;
    event.preventDefault();
    insertPath(path.replace(/^\//, ""));
  });

  async function loadTree(path, container, firstPage) {
    if (!connected()) return;
    const request = Symbol();
    pendingTreeLoads.set(container, request);
    if (container === els.treeItems) showTreePath(path);
    container.textContent = "正在读取…";
    try {
      let after = null;
      let entries = [];
      do {
        const page = firstPage ?? await call(key(), {
          op: "home", path: path || ".", after,
          hide_hidden: !els.showHidden.checked,
        });
        firstPage = null;
        if (pendingTreeLoads.get(container) !== request) return;
        if (container === els.treeItems) treeLabel = page.home_label || "主目录";
        entries.push(...page.entries.filter(entry => entry.kind === "file" || entry.kind === "dir"));
        after = page.next || null;
      } while (after);
      if (container === els.treeItems) showTreePath(path);
      container.replaceChildren();
      for (const entry of entries) {
        const full = path ? path + "/" + entry.name : entry.name;
        if (entry.kind === "dir") {
          const details = document.createElement("details");
          const summary = document.createElement("summary");
          const icon = fileIcon(entry.name, true);
          const name = document.createElement("span");
          name.className = "pg-tree-name";
          name.textContent = entry.name;
          attachTreeTip(summary, entry, full);
          summary.append(icon, name, ...treeItemActions(entry, full, path, container));
          makeDraggable(summary, full);
          const children = document.createElement("div");
          children.className = "pg-tree-children";
          details.append(summary, children);
          setupTreeDrop(summary, full, children, () => { details.open = true; details.dataset.loaded = "true"; });
          details.ontoggle = () => {
            if (details.open) expandedTree.add(full); else expandedTree.delete(full);
            rememberTree();
            if (details.open && details.dataset.loaded !== "true") { details.dataset.loaded = "true"; loadTree(full, children); }
          };
          if (expandedTree.has(full)) details.open = true;
          container.append(details);
        } else {
          const row = document.createElement("div");
          row.className = "pg-tree-file-row";
          const button = document.createElement("button");
          button.type = "button";
          button.className = "pg-tree-file";
          attachTreeTip(row, entry, full);
          button.append(fileIcon(entry.name, false), document.createTextNode(entry.name));
          button.onclick = async () => {
            if (!files.preview) return;
            try { await files.preview(full, entry.name); }
            catch (error) { treeNotice(button, error.message); }
          };
          makeDraggable(button, full);
          const actions = treeItemActions(entry, full, path, container);
          row.append(button, ...actions);
          container.append(row);
        }
      }
      if (!entries.length) container.textContent = "没有可见项目";
    } catch (error) {
      if (pendingTreeLoads.get(container) !== request) return;
      container.textContent = error.message;
      const retry = document.createElement("button");
      retry.type = "button";
      retry.className = "pg-tree-item";
      retry.textContent = "重试";
      retry.onclick = () => loadTree(path, container);
      container.append(retry);
    }
  }

  function showToolDirectory(directory, firstPage) {
    let path = String(directory || "").trim();
    if (path === "~") path = "";
    else if (path.startsWith("~/")) path = path.slice(2);
    path = path.replace(/^\/+|\/+$/g, "");
    els.tree.hidden = false;
    treeLoaded = true;
    els.treeToggle.setAttribute("aria-expanded", "true");
    showTreePath(path);
    rememberTree();
    return loadTree(path, els.treeItems, firstPage);
  }

  const resizer = els.tree.querySelector(".pg-tree-resizer");
  function resizeTree(width) {
    const maximum = Math.min(520, Math.max(180, els.section.clientWidth - 360));
    const value = Math.round(Math.max(180, Math.min(maximum, width)));
    els.tree.style.setProperty("--pg-tree-width", value + "px");
    resizer.setAttribute("aria-valuenow", String(value));
  }
  resizer.onpointerdown = event => {
    if (event.button !== 0 || matchMedia("(max-width:1000px)").matches) return;
    event.preventDefault();
    const start = event.clientX, width = els.tree.getBoundingClientRect().width;
    resizer.setPointerCapture(event.pointerId);
    resizer.onpointermove = move => resizeTree(width + (move.clientX - start));
    const finish = () => {
      if (!resizer.onpointermove) return;
      resizer.onpointermove = null;
      rememberTree();
    };
    resizer.onpointerup = finish;
    resizer.onpointercancel = finish;
    resizer.onlostpointercapture = finish;
  };
  resizer.onkeydown = event => {
    if (!["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) return;
    event.preventDefault();
    const width = els.tree.getBoundingClientRect().width;
    resizeTree(event.key === "Home" ? 180 : event.key === "End" ? 520 : width + (event.key === "ArrowRight" ? 20 : -20));
    rememberTree();
  };
  if (/^\d+px$/.test(savedTree.width || "")) els.tree.style.setProperty("--pg-tree-width", savedTree.width);
  resizer.setAttribute("aria-valuenow", String(Number.parseInt(els.tree.style.getPropertyValue("--pg-tree-width"), 10) || 280));
  els.tree.hidden = Boolean(savedTree.hidden);
  els.showHidden.checked = Boolean(savedTree.showHidden);
  els.treeToggle.setAttribute("aria-expanded", String(!els.tree.hidden));
  setupTreeDrop(els.treeItems, () => treeBase);

  els.treeToggle.onclick = () => {
    const open = els.tree.hidden;
    els.tree.hidden = !open;
    els.treeToggle.setAttribute("aria-expanded", String(open));
    rememberTree();
    if (open && !treeLoaded) { treeLoaded = true; loadTree(treeBase, els.treeItems); }
  };
  els.treeRefresh.onclick = () => loadTree(treeBase, els.treeItems);
  els.showHidden.onchange = () => { rememberTree(); loadTree(treeBase, els.treeItems); };

  els.historyToggle.onclick = () => {
    const open = els.history.hidden;
    toggleHistory(open);
  };
  els.historyClose.onclick = () => toggleHistory(false);
  document.addEventListener("click", event => {
    if (els.history.hidden || !matchMedia("(max-width:1000px)").matches) return;
    if (els.history.contains(event.target) || els.historyToggle.contains(event.target)) return;
    toggleHistory(false);
  });
  els.newChat.onclick = () => {
    if (busy) return;
    if (messages.length && !confirm("开始新对话？当前对话会保留在历史会话中。")) return;
    newChat();
  };

  // ---------------------------------------------------------------- startup

  async function start() {
    if (started || !connected()) return;
    started = true;
    try {
      await loadConfig();
    } catch (error) {
      setStatus(error.message);
    }
    try {
      await refreshHistory();
    } catch (error) {
      setStatus(error.message);
    }
    if (sessions.length) await openSession(sessions[0].id);
    else { welcome(); alignTranscript(); }
    if (!els.tree.hidden) {
      treeLoaded = true;
      loadTree(treeBase, els.treeItems);
    }
  }

  return {
    open() { start(); },
    modelLabel() { return plural(config.model); },
    refreshTree() { return loadTree(treeBase, els.treeItems); },
  };
}
