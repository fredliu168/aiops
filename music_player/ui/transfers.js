// 每次只交给控制器一首，取消后不会继续提交剩余歌曲。
let uploadSelection, transfer;
const musicFolder = () => lib.mounted_folders?.[lib.server] ?? lib.remote_folders?.[lib.server] ?? "";
function mountButton(dir) {
  const mounted = lib.mounted_folders?.[lib.server] === dir;
  return `<button class="pill ${mounted || listing.songs.length ? "" : "primary"}" data-action="mountFolder">${mounted ? "取消挂载" : "挂载此目录"}</button>`;
}
function selectUploads() {
  const songs = lib.songs.filter((s) => s.source === "local");
  if (!songs.length) return toast("请先添加本地音乐或音乐文件夹");
  const parents = [...new Set(songs.map((s) => s.path.slice(0, Math.max(s.path.lastIndexOf("/"), s.path.lastIndexOf("\\")))))];
  const folders = [...new Set([...(lib.local_folders || []), ...parents])];
  dialog("上传本地音乐", `
    <select id="uploadFolder" aria-label="本地音乐文件夹"><option value="">所有本地音乐</option>
      ${folders.map((p) => `<option value="${esc(p)}">${esc(p)}</option>`).join("")}</select>
    <div class="files" id="uploadSongs"></div>
    <div class="actions"><button id="chooseAll">全选</button><button class="primary pill end" id="chooseDest">选择目标目录</button></div>`);
  const list = $("uploadSongs");
  const selected = () => [...list.querySelectorAll("input:checked")].map((el) => +el.value);
  function update() {
    const count = selected().length;
    $("chooseAll").textContent = count && !list.querySelector("input:not(:checked)") ? "取消全选" : "全选";
    $("chooseDest").disabled = !count;
    $("chooseDest").textContent = count ? `选择目标目录 · ${count} 首` : "选择目标目录";
  }
  function draw() {
    const folder = $("uploadFolder").value;
    list.innerHTML = songs.filter((s) => !folder || s.path.startsWith(folder + "/") || s.path.startsWith(folder + "\\"))
      .map((s) => `<label><input type="checkbox" value="${s.id}"><span class="label" title="${esc(s.path)}">${esc(s.title)}<small>${esc(s.artist)} · ${esc(s.path)}</small></span></label>`).join("") || "<p>此文件夹没有已添加的歌曲</p>";
    update();
  }
  $("uploadFolder").onchange = draw;
  list.onchange = update;
  $("chooseAll").onclick = () => {
    const check = !!list.querySelector("input:not(:checked)");
    list.querySelectorAll("input").forEach((el) => (el.checked = check));
    update();
  };
  $("chooseDest").onclick = () => chooseDestination(selected());
  draw();
}
function chooseDestination(ids) {
  uploadSelection = ids;
  if (connected) browse(musicFolder());
  else connect();
}
function newRemoteFolder() {
  const dir = listing.dir;
  dialog("新建 AIOps 文件夹", `<p class="folder-path">工作目录 / ${esc(dir)}</p>
    <form id="newRemoteFolder"><input id="dirName" required placeholder="文件夹名称">
    <div class="actions"><button type="button" id="backDir">返回</button><button class="pill primary">创建并进入</button></div></form>`);
  $("backDir").onclick = () => browse(dir);
  $("newRemoteFolder").onsubmit = (e) => {
    e.preventDefault();
    send("createFolder", { dir, name: $("dirName").value.trim() });
    dialog("新建文件夹", "<p>正在创建…</p>");
  };
}
function destination(msg, navigation) {
  const count = uploadSelection.length;
  dialog("选择上传目录", navigation + `
    <div class="files">${msg.folders.map((f,i) => `<button data-action="openDir" data-index="${i}">${icon("folder")}<span class="ell">${esc(f.split("/").pop())}</span>${icon("chevron-right")}</button>`).join("")}</div>
    <p class="folder-tip">将上传 ${count} 首音频及匹配的歌词、封面和本地评论。保留本地文件，不覆盖同名文件。</p>
    <div class="actions"><button id="createDir">${icon("folder-plus")}新建文件夹</button>
    <button id="uploadHere" class="primary pill end">上传到此目录</button></div>`);
  $("createDir").onclick = newRemoteFolder;
  $("uploadHere").onclick = () => startBatch(uploadSelection, msg.dir, false);
}
function confirmCleanup(ids) {
  const copies = ids.map((id) => byId.get(lib.uploads?.[id]?.remote_id));
  if (copies.some((s) => !s || !connected || s.server !== lib.server))
    return toast("请先连接上传时的 AIOps 服务器");
  dialog("移到废纸篓？", `<p>将再次校验服务器文件和本地音频。通过后，以下 ${ids.length} 首本地音频会移到系统废纸篓，歌单改用 AIOps 版本。保留本地歌词、封面和评论库。</p>
    <div class="files">${ids.map((id) => `<p class="folder-path">${esc(byId.get(id).path)}</p>`).join("")}</div>
    <div class="actions"><button class="pill" data-action="close">取消</button><button class="pill error" id="confirmTrash">校验并移到废纸篓</button></div>`);
  $("confirmTrash").onclick = () => startBatch(ids, "", true);
}
function startBatch(ids, dir, clean) {
  transfer = {ids, dir, clean, server:lib.server, index:0, ok:[], errors:[]};
  uploadSelection = null;
  dialog(clean ? "核对本地副本" : "上传到 AIOps", `<div class="ell" id="transferSong"></div>
    <progress id="transferBar" max="1"></progress><p id="transferStage"></p>
    <div class="actions"><button class="pill" data-action="close">取消剩余任务</button></div>`);
  nextTransfer();
}
function nextTransfer() {
  const { ids, dir, clean, server, index, ok, errors } = transfer;
  if (index === ids.length) {
    transfer = null;
    dialog(clean ? "清理结果" : "上传结果", `<p>${clean ? "已移到废纸篓" : "已上传并校验"} ${ok.length} 首${errors.length ? "，未完成 " + errors.length + " 首" : ""}</p>
      ${!clean && ok.length ? '<p class="folder-tip">已加入 AIOps 音乐。下次连接同一服务器即可播放。</p>' : ""}
      <div class="files">${errors.map((e) => `<p class="folder-path">${esc(e)}</p>`).join("")}</div>
      <div class="actions">${!clean && ok.length ? '<button class="pill" id="cleanBatch">清理本地音频…</button>' : ""}
      <button class="pill primary" data-action="close">完成</button></div>`);
    if ($("cleanBatch")) $("cleanBatch").onclick = () => confirmCleanup(ok);
    return;
  }
  const id = ids[index];
  $("transferSong").textContent = `${index+1} / ${ids.length}　${byId.get(id)?.title || "歌曲"}`;
  $("transferStage").textContent = "正在准备…";
  $("transferBar").removeAttribute("value");
  send(clean ? "trashUploaded" : "uploadMusic", {id, dir, server, remoteId:lib.uploads?.[id]?.remote_id});
}
function transferEvent(msg) {
  if (!transfer || !modal.open || !$("transferBar")) return;
  if (msg.event === "transferProgress") {
    $("transferBar").value = msg.done / msg.total;
    $("transferStage").textContent = msg.stage + " · " + Math.round(100 * msg.done / msg.total) + "%";
    return;
  }
  const id = transfer.ids[transfer.index++];
  if (msg.event === "transferDone") transfer.ok.push(id);
  else transfer.errors.push((byId.get(id)?.title || "歌曲") + " · " + msg.text);
  nextTransfer();
}
