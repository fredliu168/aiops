// Playground: encrypted streaming chat with a Node/Pi worker.
//
// The page talks to `/v1/call` for configuration and saved sessions, and to
// `/v1/playground` for the reply stream. Every chunk on that stream is its own
// AES-GCM envelope, numbered by the nonce so the client can reject reordering
// or truncation.

const $id = id => document.getElementById(id);

export function initPlayground({ getKey, call, encode, decode }) {
  const els = {
    section: $id("playground"),
    host: $id("pg-host"),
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
    dialog: $id("pg-config-dialog"),
    configForm: $id("pg-config-form"),
    modelList: $id("pg-model-list"),
    modelHint: $id("pg-model-hint"),
    fetchModels: $id("pg-fetch-models"),
    customModel: $id("pg-custom-model"),
    addModel: $id("pg-add-model"),
    configCancel: $id("pg-config-cancel"),
  };

  let started = false;
  let config = { endpoint: "", model: "", hasKey: false, models: [] };
  let sessions = [];
  let messages = [];
  let current = { id: "", title: "" };
  let controller = null;
  let saving = Promise.resolve();
  let historyRevision = 0;
  let followLatest = true;
  let treeBase = "";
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
    return body;
  }

  function actionButton(label, title, handler) {
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = label;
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
    const label = document.createElement("strong");
    label.textContent = role === "user" ? "你" : "AI";
    row.replaceChildren(label, content(role, text));
    if (role === "user") return;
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
      actionButton("复制", "复制回复", () => copyText(row.turn.text)),
      actionButton("原文", "查看 Markdown 原文", () => toggleSource(row)),
      actionButton("重试", "重新生成这条回复", () => retryTurn(row)),
      actionButton("删除", "删除这条回复", () => deleteTurn(row)),
    );
    row.append(info, tools);
  }

  function toggleSource(row) {
    const currentBody = row.querySelector(":scope > .pg-md, :scope > p");
    const showingSource = currentBody?.dataset.source === "true";
    const next = content(showingSource ? "assistant" : "user", row.turn.text);
    next.dataset.source = String(!showingSource);
    currentBody.replaceWith(next);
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
    } catch {
      setStatus("复制失败，请重试");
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
    for (const prompt of ["查看主目录", "查询系统信息", "查看磁盘占用"]) {
      const chip = document.createElement("button");
      chip.type = "button";
      chip.className = "pg-chip";
      chip.textContent = prompt;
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

  function setBusy(on) {
    busy = on;
    els.historyList.inert = on;
    els.clear.disabled = on;
    els.send.disabled = on;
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

  async function streamChat(history, onEvent, signal) {
    if (!connected()) throw Error("未连接");
    const offering = await fetch("/v1/challenge", { method: "POST", cache: "no-store" });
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
        model: els.model.value || config.model,
        messages: history.map(({ role, text }) => ({ role, text })),
      })),
    );
    const response = await fetch("/v1/playground", {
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

  async function generate(history, previous) {
    if (busy) return false;
    if (!config.models.length) { openConfig(); return false; }
    setBusy(true);
    setStatus("AI 正在处理…");
    followLatest = true;
    const details = document.createElement("details");
    details.className = "pg-process";
    details.open = true;
    details.innerHTML = "<summary>思考与执行过程</summary><div></div>";
    details.lastChild.textContent = "正在处理请求…";
    if (previous) previous.before(details); else els.log.append(details);
    let draft = null;
    controller = new AbortController();
    try {
      const reply = await streamChat(history, async event => {
        if (!els.section.isConnected) return;
        if (event.type === "tool") {
          if (typeof event.directory === "string") showToolDirectory(event.directory);
          const line = document.createElement("p");
          line.textContent = event.name || "工具";
          details.lastChild.append(line);
          if (typeof event.detail === "string" && event.detail) {
            const detail = document.createElement("pre");
            detail.textContent = event.detail.slice(0, 8000);
            details.lastChild.append(detail);
          }
          setStatus(event.name || "正在执行");
          alignTranscript();
          return;
        }
        if (event.type === "begin") { draft?.remove(); draft = null; return; }
        if (event.type !== "delta" || !event.text) return;
        if (!draft) {
          draft = document.createElement("div");
          draft.className = "pg-turn";
          const label = document.createElement("strong");
          label.textContent = "AI";
          draft.append(label, document.createElement("p"));
          details.after(draft);
        }
        draft.lastChild.append(document.createTextNode(event.text));
        followLatest = true;
        alignTranscript();
        setStatus("AI 正在回复…");
      }, controller.signal);
      draft?.remove();
      details.open = false;
      const row = previous || add("assistant", reply.text, reply.meta);
      if (previous) {
        Object.assign(row.turn, { text: reply.text, meta: reply.meta });
        renderTurn(row);
      }
      row.prepend(details);
      setStatus("");
      alignTranscript();
      save();
      return true;
    } catch (error) {
      details.open = false;
      draft?.remove();
      setStatus(controller?.signal.aborted ? "已停止" : (error.message || "请求失败"));
      return false;
    } finally {
      controller = null;
      setBusy(false);
      if (els.section.isConnected) els.prompt.focus({ preventScroll: true });
    }
  }

  els.form.onsubmit = async event => {
    event.preventDefault();
    const text = els.prompt.value.trim();
    if (!text || busy) return;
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

  function showTreePath(path) {
    treeBase = path;
    const parts = path.split("/").filter(Boolean);
    els.treePath.replaceChildren();
    const crumb = (label, target) => {
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = label;
      button.title = target ? "/" + target : "/";
      button.onclick = () => { showTreePath(target); loadTree(target, els.treeItems); };
      els.treePath.append(button);
    };
    crumb("~", "");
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

  async function loadTree(path, container) {
    if (!connected()) return;
    container.textContent = "正在读取…";
    try {
      const page = await call(key(), {
        op: "home",
        path: path || ".",
        hide_hidden: !els.showHidden.checked,
      });
      container.replaceChildren();
      for (const entry of page.entries) {
        const full = path ? path + "/" + entry.name : entry.name;
        if (entry.kind === "dir") {
          const details = document.createElement("details");
          const summary = document.createElement("summary");
          const button = document.createElement("button");
          button.type = "button";
          button.className = "pg-tree-item";
          button.textContent = entry.name;
          button.title = "/" + full;
          button.onclick = event => {
            event.preventDefault();
            showTreePath(full);
            insertPath(full);
          };
          summary.append(button);
          const children = document.createElement("div");
          children.className = "pg-tree-children";
          details.append(summary, children);
          details.ontoggle = () => {
            if (details.open && details.dataset.loaded !== "true") {
              details.dataset.loaded = "true";
              loadTree(full, children);
            }
          };
          container.append(details);
        } else {
          const button = document.createElement("button");
          button.type = "button";
          button.className = "pg-tree-item";
          button.textContent = entry.name;
          button.title = "/" + full + " · " + (entry.bytes ?? 0) + " 字节";
          button.onclick = () => insertPath(full);
          container.append(button);
        }
      }
      if (!page.entries.length) container.textContent = "没有项目";
    } catch (error) {
      container.textContent = error.message;
      const retry = document.createElement("button");
      retry.type = "button";
      retry.className = "pg-tree-item";
      retry.textContent = "重试";
      retry.onclick = () => loadTree(path, container);
      container.append(retry);
    }
  }

  function showToolDirectory(directory) {
    let path = String(directory || "").trim();
    if (path === "~") path = "";
    else if (path.startsWith("~/")) path = path.slice(2);
    path = path.replace(/^\/+|\/+$/g, "");
    els.tree.hidden = false;
    treeLoaded = true;
    els.treeToggle.setAttribute("aria-expanded", "true");
    showTreePath(path);
    loadTree(path, els.treeItems);
  }

  els.treeToggle.onclick = () => {
    const open = els.tree.hidden;
    els.tree.hidden = !open;
    els.treeToggle.setAttribute("aria-expanded", String(open));
    if (open && !treeLoaded) {
      treeLoaded = true;
      loadTree(treeBase, els.treeItems);
    }
  };
  els.treeRefresh.onclick = () => loadTree(treeBase, els.treeItems);
  els.showHidden.onchange = () => loadTree(treeBase, els.treeItems);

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
    els.host.textContent = location.host;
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
  };
}
