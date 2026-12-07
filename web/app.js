import { initPlayground } from "./playground.js";

const $ = id => document.getElementById(id);
const encoder = new TextEncoder();
const decoder = new TextDecoder();

export function formatFileSize(bytes) {
  if (bytes == null) return "—";
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = bytes, index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  return value.toLocaleString("zh-CN", {maximumFractionDigits: 2}) + " " + units[index];
}

export function encode(bytes) {
  let raw = "";
  for (let i = 0; i < bytes.length; i += 16384) {
    raw += String.fromCharCode(...bytes.subarray(i, i + 16384));
  }
  return btoa(raw);
}
export const decode = value => Uint8Array.from(atob(value), c => c.charCodeAt(0));
export async function importSecret(hex) {
  if (!/^[a-f0-9]{64}$/i.test(hex)) throw Error("密钥格式错误");
  return crypto.subtle.importKey("raw", Uint8Array.from(hex.match(/../g), s => parseInt(s, 16)), "HKDF", false, ["deriveKey"]);
}

export async function call(key, operation, base = "", signal) {
  const offer = await fetch(base + "/v1/challenge", {method: "POST", signal, cache:"no-store"});
  if (!offer.ok) throw Error("无法建立连接");
  const {challenge} = await offer.json();
  async function derive(direction) {
    return crypto.subtle.deriveKey({name:"HKDF",hash:"SHA-256",salt:encoder.encode(challenge),
      info:encoder.encode("api-ssh/v1/" + direction)}, key, {name:"AES-GCM",length:256}, false, ["encrypt","decrypt"]);
  }
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const data = await crypto.subtle.encrypt({name:"AES-GCM",iv}, await derive("request"), encoder.encode(JSON.stringify(operation)));
  const res = await fetch(base + "/v1/call", {method:"POST", signal, headers:{"Content-Type":"application/json"},
    body:JSON.stringify({challenge,iv:encode(iv),data:encode(new Uint8Array(data))})});
  if (!res.ok) throw Error(res.status === 401 ? "认证失败或请求已过期" : "请求失败 " + res.status);
  const reply = await res.json();
  if (reply.challenge !== challenge) throw Error("响应标识错误");
  const plain = await crypto.subtle.decrypt({name:"AES-GCM",iv:decode(reply.iv)}, await derive("response"), decode(reply.data));
  const result = JSON.parse(decoder.decode(plain));
  if ("error" in result) throw Error(result.error);
  return result.ok;
}

async function digest(bytes) {
  return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",bytes)), b=>b.toString(16).padStart(2,"0")).join("");
}
if (typeof document !== "undefined") {
  let key, current = [], busy = false, playground;
  function icon(button,symbol,label){
    button.classList.add("icon-action");
    button.setAttribute("aria-label",label);
    button.title=label;
    button.textContent=symbol;
  }
  for(const [id,symbol] of Object.entries({newfile:"⊕",mkdir:"🗀",up:"↑",refresh:"↻",folder:"📂", "bulk-download":"⇩","bulk-delete":"🗑"})){
    icon($(id),symbol,$(id).textContent);
  }
  const uploadLabel=$("upload").parentElement;
  uploadLabel.firstChild.textContent="⇧";
  uploadLabel.title="上传文件";
  $("upload").setAttribute("aria-label","上传文件");
  const recordKey="xunzhan.uploads.v1";
  let stored=[];
  try{stored=JSON.parse(sessionStorage.getItem(recordKey)||"[]");}catch{}
  const history=new Map(stored.map(r=>[r.path,{...r,state:r.state==="传输中"?"待续传":r.state}]));
  function renderHistory(){
    const container=$("upload-history");
    container.replaceChildren();
    for(const r of [...history.values()].reverse()){
      const line=document.createElement("div");
      line.className="transfer-row";
      const item=document.createElement("div");item.className="transfer-file";
      const direction=document.createElement("span");direction.className="transfer-dir";
      direction.textContent=r.direction==="下载"?"↓":"↑";direction.title=r.direction||"上传";direction.setAttribute("aria-label",direction.title);
      const name=document.createElement("b");name.textContent=r.name||r.path.split("/").pop();name.title=r.path;
      const path=document.createElement("small");path.textContent="/"+r.path.split("/").slice(0,-1).join("/");path.title=path.textContent;
      item.append(direction,name,path);
      const state=document.createElement("span");state.textContent=r.state;
      state.className="transfer-state"+(r.state==="已完成"?" done":r.state==="待续传"?" paused":"");
      const size=document.createElement("span");size.className="transfer-size";
      size.textContent=r.state==="已完成"?formatFileSize(r.total):formatFileSize(r.offset)+" / "+formatFileSize(r.total);
      if(r.state!=="已完成" && r.total>0){
        const bar=document.createElement("progress");bar.max=r.total;bar.value=r.offset;bar.setAttribute("aria-label","传输进度");size.append(bar);
      }
      line.append(item,state,size);
      if(r.direction!=="下载" && r.state==="待续传"){
        const resume=document.createElement("button");resume.className="transfer-resume";resume.textContent="选择文件续传";
        const input=document.createElement("input");input.type="file";input.hidden=true;
        resume.onclick=()=>input.click();
        input.onchange=()=>run(async()=>{
          const file=input.files[0];
          if(!file || file.size!==r.total || file.name!==r.name) throw Error("请选择原文件");
          await uploadFile(file,r.path.split("/"),r.id);await list(current);
        });
        line.append(resume,input);
      }
      container.append(line);
    }
    if(!history.size){const empty=document.createElement("p");empty.className="transfer-empty";empty.textContent="暂无传输记录";container.append(empty);}
  }
  const runningUploads=new Set();
  async function reloadRecords(){
    const records=await call(key,{op:"list"},"/history");
    history.clear();
    for(const record of records.reverse()){
      if(record.state==="传输中" && !runningUploads.has(record.rid) && record.direction==="上传") record.state="待续传";
      history.set(record.rid,record);
    }
    renderHistory();
  }
  async function journal(record){
    history.set(record.rid,record);renderHistory();
    await call(key,{op:"save",record},"/history");
  }
  function persistHistory(){
    try{sessionStorage.setItem(recordKey,JSON.stringify([...history.values()]));}catch{}
    renderHistory();
  }
  renderHistory();
  function progress(phase,name,done,total){
    const downloading=phase==="下载";
    const bar=$(downloading?"download-bar":"transfer-bar");
    const label=$(downloading?"download-text":"transfer-text");
    $(downloading?"download-popup":"transfer").hidden=false;
    if(total==null){
      bar.removeAttribute("value");
      label.textContent=phase+" · "+name;
      return;
    }
    const percent=total ? Math.floor(done*100/total) : 100;
    bar.value=percent;
    label.textContent=phase+" · "+name+" · "+percent+"%（"+formatFileSize(done)+" / "+formatFileSize(total)+"）";
  }
  async function run(action) {
    if (busy) return;
    busy = true;
    $("status").textContent = "处理中…";
    try { await action(); $("status").textContent = "已连接"; }
    catch (e) { $("status").textContent = e.message; }
    finally { busy = false; $("transfer").hidden=true; $("download-popup").hidden=true; }
  }
  let editing, cursor, workspace=null;
  const tree=new Map(), expanded=new Set([""]);
  let homeLabel="Home";
  const cursors=new Map();
  function remember(parts,page,append) {
    const id=parts.join("/");
    tree.set(id,[...(append?(tree.get(id)||[]):[]),...page.entries.filter(e=>e.kind==="dir")]);
    cursors.set(id,page.next);
  }
  async function loadBranch(parts,after=null) {
    const page=await call(key,{op:"home",hide_hidden:!$("show-hidden").checked,path:parts.join("/")||".",after});
    remember(parts,page,Boolean(after));
  }
  function control(label,handler){
    const el=document.createElement("button"); el.textContent=label;el.onclick=()=>run(handler);return el;
  }
  function drawTree() {
    const rootLabel=homeLabel;
    $("crumbs").replaceChildren(control(rootLabel,()=>list([])));
    current.forEach((name,i)=>$("crumbs").append(" › ",control(name,()=>list(current.slice(0,i+1)))));
    $("tree").replaceChildren();
    function branch(parent,parts,entry) {
      const id=parts.join("/"), open=expanded.has(id), name=entry?.name||rootLabel;
      const row=document.createElement("div");row.className="folder-row";
      const toggle=control(open?"▾":"▸",async()=>{
        if(open) expanded.delete(id);
        else {if(!tree.has(id)) await loadBranch(parts);expanded.add(id);}
        drawTree();
      });
      toggle.setAttribute("aria-label",(open?"折叠 ":"展开 ")+name);
      toggle.setAttribute("aria-expanded",String(open));
      const link=control(name,()=>list(parts));link.className="folder-name";link.title=[rootLabel,...parts].join("/");
      if(id===current.join("/"))row.setAttribute("aria-current","location");
      row.append(toggle,link);
      parent.append(row);
      if(open){
        const group=document.createElement("div");group.className="branches";parent.append(group);
        for(const child of tree.get(id)||[]) branch(group,[...parts,child.name],child);
        if(cursors.get(id)) group.append(control("加载更多",async()=>{await loadBranch(parts,cursors.get(id));drawTree();}));
      }
    }
    branch($("tree"),[],null);
  }
  $("show-hidden").onchange=()=>run(async()=>{
    tree.clear();expanded.clear();cursors.clear();
    let path=current;
    const hidden=path.findIndex(part=>part.startsWith("."));
    if(!$("show-hidden").checked && hidden>=0) path=path.slice(0,hidden);
    for(let depth=0;depth<path.length;depth++) await loadBranch(path.slice(0,depth));
    await list(path);
  });
  $("tree-refresh").onclick=()=>run(async()=>{
    for(const id of expanded) await loadBranch(id?id.split("/"):[]);
    await list(current);
  });
  function relative(parts){
    if(workspace===null) return null;
    const prefix=workspace.split("/").filter(Boolean);
    return prefix.every((n,i)=>parts[i]===n)?parts.slice(prefix.length):null;
  }
  function localName(label,base=relative(current)) {
    const name=window.prompt(label);
    if(name===null) return null;
    if(!name || name==="." || name===".." || name.includes("/")) throw Error("请输入单个有效名称");
    return [...base,name].join("/");
  }
  function editor(path,mode,text="",original=null) {
    editing={path,mode,original};
    $("append-mode").hidden=mode!=="edit";
    $("title").textContent={create:"新建文本",edit:"编辑文本",append:"追加文本"}[mode];
    if(location.hash==="#nginx") $("title").textContent=mode==="create"?"新建 Nginx 配置":"编辑 Nginx 配置";
    $("filename").textContent=location.hash==="#nginx"?"/"+path:path;
    $("content").value=text;
    $("editerror").textContent="";
    $("editor").showModal();
    $("content").focus();
    updateEditPosition();
  }
  function updateEditPosition(){
    const field=$("content"), end=field.selectionEnd;
    const lines=field.value.slice(0,end).split("\n");
    $("edit-position").textContent="行 "+lines.length+" · 列 "+(lines.at(-1).length+1);
  }
  for(const event of ["keyup","click","input","select"]) $("content").addEventListener(event,updateEditPosition);
  function resizeEditor(expanded){
    $("editor").classList.toggle("expanded",expanded);
    const button=$("editor-size");
    button.title=expanded?"还原编辑器":"放大编辑器";
    button.setAttribute("aria-label",button.title);
    button.setAttribute("aria-pressed",String(expanded));
    button.querySelector("path").setAttribute("d",expanded?"M3 9h6V3m6 0v6h6M9 21v-6H3m18 0h-6v6":"M9 3H3v6m12-6h6v6M3 15v6h6m12-6v6h-6");
  }
  $("editor-size").onclick=()=>resizeEditor(!$("editor").classList.contains("expanded"));
  $("editor").onclose=()=>resizeEditor(false);
  $("close-editor").onclick=()=>$("editor").close();
  $("editor").onkeydown=event=>{
    if((event.ctrlKey || event.metaKey) && event.key.toLowerCase()==="s"){
      event.preventDefault(); $("save").click();
    }
  };
  async function editTextFile(path) {
    const bytes=decode((await call(key,{op:"read",path})).data);
    const text=new TextDecoder("utf-8",{fatal:true,ignoreBOM:true}).decode(bytes);
    editor(path,"edit",text,await digest(bytes));
  }
  $("append-mode").onclick=()=>{
    if(!confirm("切换为追加模式？编辑框将清空，原文件内容会保留。")) return;
    editing.mode="append";$("content").value="";$("title").textContent="追加文本";$("append-mode").hidden=true;$("content").focus();
  };
  $("cancel").onclick=()=>$("editor").close();
  $("save").onclick=()=>run(async()=>{
    try {
      const {path,mode,original}=editing, text=$("content").value;
      await call(key,mode==="create"?{op:"upload",path,data:encode(encoder.encode(text))}:{op:"edit",path,text,original,append:mode==="append"});
      $("editor").close();
      if(location.hash==="#playground") await playground?.refreshTree();
      else if(location.hash==="#nginx") await listNginx();
      else await list(current);
    } catch(e){$("editerror").textContent=e.message;throw e;}
  });
  $("mkdir").onclick=()=>run(async()=>{const path=localName("新目录名称");if(path){await call(key,{op:"mkdir",path});await list(current);}});
  $("newfile").onclick=()=>run(async()=>{const path=localName("新文件名称");if(path)editor(path,"create");});
  $("more").onclick=()=>run(()=>list(current,cursor));
  function selection(){
    return [...$("items").querySelectorAll("input[data-kind]")];
  }
  function updateSelection(){
    const boxes=selection(), count=boxes.filter(b=>b.checked).length;
    $("count").textContent="已选 "+count+" 项";
    $("select-all").disabled=!boxes.length;
    $("select-all").checked=boxes.length>0 && count===boxes.length;
    $("select-all").indeterminate=count>0 && count<boxes.length;
    $("bulk-delete").disabled=$("bulk-download").disabled=!count;
  }
  $("select-all").onchange=()=>{
    for(const box of selection()) box.checked=$("select-all").checked;
    updateSelection();
  };
  function tarHeader(name,size,type){
    const block=new Uint8Array(512);
    const put=(offset,text)=>block.set(encoder.encode(text),offset);
    const octal=(value,width)=>value.toString(8).padStart(width-1,"0")+"\0";
    put(0,name);put(100,octal(type==="5"?0o755:0o644,8));put(108,octal(0,8));put(116,octal(0,8));
    put(124,octal(size,12));put(136,octal(Math.floor(Date.now()/1000),12));
    put(148,"        ");put(156,type);put(257,"ustar\0");put(263,"00");
    put(148,block.reduce((sum,b)=>sum+b,0).toString(8).padStart(6,"0")+"\0 ");
    return block;
  }
  function paxField(key,value){
    const body=" "+key+"="+value+"\n";
    const bytes=encoder.encode(body).length;
    let length=bytes+1;
    while(bytes+String(length).length!==length) length=bytes+String(length).length;
    return String(length)+body;
  }
  async function downloadArchive(entries,name,signal){
    progress("下载",name,0,null);
    const handle=window.showSaveFilePicker && await showSaveFilePicker({suggestedName:name});
    const output=handle && await handle.createWritable();
    const chunks=[];
    let buffered=0;
    async function write(bytes){
      signal.throwIfAborted();
      if(output) return output.write(bytes);
      buffered+=bytes.length;
      if(buffered>128*1024**2) throw Error("此浏览器支持的归档下载上限为 128 MB");
      chunks.push(bytes);
    }
    const pad=size=>write(new Uint8Array((512-size%512)%512));
    try{
      let index=0;
      async function header(path,size,type){
        const fields=encoder.encode(paxField("path",path)+paxField("size",String(size)));
        await write(tarHeader("PaxHeaders/"+index,fields.length,"x"));
        await write(fields);await pad(fields.length);
        await write(tarHeader("entry-"+index++,size<8**11?size:0,type));
      }
      async function add(source,path,kind){
        signal.throwIfAborted();
        if(kind==="dir"){
          await header(path+"/",0,"5");
          let after=null;
          do{
            const page=await call(key,{op:"page",path:source,after},"",signal);
            for(const child of page.entries){
              if(child.kind==="dir"||child.kind==="file")
                await add(source+"/"+child.name,path+"/"+child.name,child.kind);
            }
            after=page.next;
          }while(after);
        }else{
          await downloadFile(source,path.split("/").pop(),null,signal,async total=>{
            if(!output && buffered+total>128*1024**2)throw Error("此浏览器支持的归档下载上限为 128 MB");
            await header(path,total,"0");
            return {write,close:()=>pad(total),abort:async()=>{}};
          });
        }
      }
      for(const entry of entries)await add(entry.path,entry.name,entry.kind);
      await write(new Uint8Array(1024));
      if(output) await output.close();
      else {
        const url=URL.createObjectURL(new Blob(chunks,{type:"application/x-tar"}));
        const link=document.createElement("a");link.href=url;link.download=name;link.click();
        setTimeout(()=>URL.revokeObjectURL(url),30000);
      }
    }catch(error){
      if(output) await output.abort().catch(()=>{});
      throw error;
    }
  }
  async function batch(remove,signal){
    const chosen=selection().filter(b=>b.checked);
    if(!chosen.length) return;
    if(!remove){
      const entries=chosen.map(box=>({name:box.value,kind:box.dataset.kind,path:[...relative(current),box.value].join("/")}));
      const first=entries[0];
      if(entries.length===1 && first.kind==="file") await downloadFile(first.path,first.name,null,signal);
      else await downloadArchive(entries,entries.length===1?first.name+".tar":"服务器文件.tar",signal);
      for(const box of chosen)box.checked=false;
      updateSelection();
      return;
    }
    const names=chosen.slice(0,5).map(b=>b.value).join("、");
    if(!confirm("删除选中的 "+chosen.length+" 项（"+names+(chosen.length>5?"…":"")+"）？选中的文件夹及其内容也会被删除。")) return;
    const base=relative(current);
    for(const [index,box] of chosen.entries()){
      signal?.throwIfAborted();
      const path=[...base,box.value].join("/"), dir=box.dataset.kind==="dir";
      try {
        await call(key,{op:"delete",path,recursive:dir});
      } catch(e){throw Error("已完成 "+index+"/"+chosen.length+" 项，"+box.value+"："+e.message);}
      box.checked=false;
      if(remove) box.closest("tr").remove();
      updateSelection();
    }
    if(remove) await list(current);
  }
  $("bulk-delete").onclick=()=>run(()=>batch(true));
  $("bulk-download").onclick=()=>run(()=>withDownload(signal=>batch(false,signal)));
  async function list(path, after=null) {
    const page=await call(key,{op:"home",hide_hidden:!$("show-hidden").checked,path:path.join("/")||".",after});
    const {entries,next}=page;
    workspace=page.workspace;
    homeLabel=page.home_label||"Home";
    const writable=relative(path)!==null;
    for(const id of ["newfile","mkdir","upload","folder"]) $(id).disabled=!writable;
    remember(path,page,Boolean(after));
    for(let i=0;i<=path.length;i++) expanded.add(path.slice(0,i).join("/"));
    cursor=next; $("more").hidden=!next;
    current = path;drawTree();
    if ($("file-path-input")) $("file-path-input").value = "/" + path.join("/");
    if (!after) $("file-panel").querySelector(".scroll-table").scrollTop = 0;
    $("up").disabled = !path.length;
    if(!after) $("items").replaceChildren();
    for (const entry of entries) {
      const row=document.createElement("tr");
      const cell=value=>{const td=row.insertCell();td.textContent=value;return td;};
      const child=[...path,entry.name], target=relative(child)?.join("/");
      const dir=entry.kind==="dir", file=entry.kind==="file";
      const editable=writable && file && entry.bytes<=4*1024**2;
      async function openText(mode){
        const bytes=decode((await call(key,{op:"read",path:target})).data);
        const text=new TextDecoder("utf-8",{fatal:true,ignoreBOM:true}).decode(bytes);
        editor(target,mode,mode==="edit"?text:"",await digest(bytes));
      }
      const pick=cell("");
      if(writable && (dir||file)){
        const box=document.createElement("input");
        box.type="checkbox";box.dataset.kind=entry.kind;box.value=entry.name;
        box.setAttribute("aria-label","选择 "+entry.name);box.onchange=updateSelection;pick.append(box);
      }
      const title=cell("");
      title.className=dir?"dir-name":"file-name";
      if(dir||(file && writable)) title.append(control(entry.name,dir?()=>list(child):()=>previewFile(target,entry.name)));
      else title.append(document.createTextNode(entry.name));
      cell(dir?"文件夹":file?"文件":"其他");
      const sizeCell = cell(formatFileSize(entry.bytes));
      if (entry.bytes != null) sizeCell.title = entry.bytes.toLocaleString("zh-CN") + " 字节";
      const perm=cell(entry.permissions || "—");
      perm.className="perm";
      perm.title="所有者 / 所属组 / 其他用户；r 读，w 写，x 执行或进入目录";
      cell(entry.modified===null?"—":new Date(entry.modified*1000).toLocaleString());
      const actions=cell("");
      actions.className="row-actions";
      const download=control("下载",()=>withDownload(signal=>(dir?downloadFolder:downloadFile)(target,entry.name,undefined,signal)));
      const remove=control("删除",async()=>{
        if(!confirm("删除 /"+target+"？")) return;
        const recursive=dir && confirm("同时删除目录内的所有内容？取消将仅尝试删除空目录。");
        await call(key,{op:"delete",path:target,recursive});await list(path);
      });
      const rename=control("重命名",()=>{
        const existing=title.querySelector("input");
        if(existing) { existing.focus(); return; }
        const original=[...title.childNodes];
        const form=document.createElement("form");
        const input=document.createElement("input");
        input.value=entry.name;
        input.required=true;
        input.setAttribute("aria-label","新文件名");
        const save=document.createElement("button");
        save.type="submit"; save.textContent="保存";
        const cancel=document.createElement("button");
        cancel.type="button"; cancel.textContent="取消";
        cancel.onclick=()=>{title.replaceChildren(...original);rename.focus();};
        input.onkeydown=e=>{if(e.key==="Escape") cancel.click();};
        form.onsubmit=e=>{
          e.preventDefault();
          const name=input.value;
          if(name===entry.name) { cancel.click(); return; }
          run(async()=>{
            save.disabled=cancel.disabled=input.disabled=true;
            try {
              await call(key,{op:"rename",path:target,name});
              await list(path);
            } finally { save.disabled=cancel.disabled=input.disabled=false; }
          });
        };
        form.append(input,save,cancel);
        title.replaceChildren(form);
        input.focus(); input.select();
      });
      icon(download,"⇩","下载 "+entry.name);
      icon(remove,"🗑","删除 "+entry.name);
      icon(rename,"🏷","重命名 "+entry.name);
      download.disabled=!writable || !(file||dir);
      remove.disabled=!writable;
      rename.disabled=!writable || !file;
      download.title=!writable?"当前目录不支持下载":download.disabled?"此类型不支持下载":"下载 "+entry.name;
      remove.title=!writable?"当前目录不支持删除":"删除 "+entry.name;
      rename.title=!writable?"当前目录不支持重命名":rename.disabled?"此类型不支持重命名":"重命名 "+entry.name;
      if(editable) {
        const edit=control("编辑",()=>openText("edit"));
        icon(edit,"✎","编辑 "+entry.name);
        actions.append(edit);
      }
      actions.append(rename,download,remove);
      $("items").append(row);
    }
    updateSelection();
    $("empty").hidden=$("items").children.length>0;
  }
  let viewerLibrary,viewerController;
  function setPreviewSize(large){
    $("preview").classList.toggle("maximized",large);
    const label=large?"还原预览窗口":"放大预览";
    $("preview-size").title=label;
    $("preview-size").setAttribute("aria-label",label);
    $("preview-size").setAttribute("aria-pressed",String(large));
    window.dispatchEvent(new Event("resize"));
  }
  $("preview-size").onclick=()=>setPreviewSize(!$("preview").classList.contains("maximized"));
  $("preview-close").onclick=()=>$("preview").close();
  $("preview").onclose=()=>{setPreviewSize(false);viewerController?.destroy?.();viewerController=null;$("viewer").replaceChildren();};
  function loadViewer(){
    if(!viewerLibrary) viewerLibrary=new Promise((resolve,reject)=>{
      const script=document.createElement("script");
      script.src="/file-viewer/flyfish-file-viewer-web-full.iife.js";
      script.onload=()=>resolve(window.FlyfishFileViewerWebFull);
      script.onerror=()=>{viewerLibrary=null;reject(Error("预览组件加载失败"));};
      document.head.append(script);
    });
    return viewerLibrary;
  }
  async function previewFile(path,name){
    $("preview-name").textContent=name;$("viewer").textContent="加载预览中…";$("preview").showModal();
    try{
      const direct=await openTransfer({direction:"download",path});
      const info=await direct(0,null,true), total=Number(info.headers.get("x-total"));
      if(total>128*1024**2) throw Error("在线预览上限为 128 MB，请下载后打开");
      const version=info.headers.get("x-version"), chunks=[];
      for(let offset=0;offset<total;){
        if(!$("preview").open)return;
        const response=await direct(offset);
        if(response.headers.get("x-version")!==version) throw Error("文件已更改，请重新预览");
        const chunk=await response.blob();if(!chunk.size)throw Error("预览读取中断");
        chunks.push(chunk);offset+=chunk.size;
      }
      const lib=await loadViewer();if(!$("preview").open)return;
      lib.setDefaultFullAssetBaseUrl(new URL("/file-viewer/",location.href));
      $("viewer").replaceChildren();
      viewerController=lib.mountViewer($("viewer"),{file:new File(chunks,name),filename:name,options:{locale:"zh-CN"}});
    } catch(e){$("viewer").textContent=e.message;}
  }
  let activeDownload;
  $("cancel-download").onclick = () => {
    activeDownload?.abort(new DOMException("下载已取消", "AbortError"));
    $("cancel-download").disabled = true;
  };
  async function withDownload(action) {
    const controller = new AbortController();
    activeDownload = controller;
    $("cancel-download").disabled = false;
    try {
      return await action(controller.signal);
    } finally {
      activeDownload = null;
      $("download-popup").hidden = true;
    }
  }
  async function openTransfer(file,signal){
    let {token}=await call(key,{op:"transfer",file},"",signal);
    return async function chunk(offset,body,probe=false){
      const send=()=>fetch("/v1/data",{method:"POST",signal,cache:"no-store",headers:{
        Authorization:"Bearer "+token,"X-Offset":String(offset),...(probe?{"X-Probe":"1"}:{})},body});
      let response=await send();
      if(response.status===401){
        ({token}=await call(key,{op:"transfer",file},"",signal));
        response=await send();
      }
      if(!response.ok) throw Error(await response.text() || "文件传输失败");
      return response;
    };
  }
  async function downloadFile(path,name,directory,signal,openEntry){
          signal.throwIfAborted();
          progress("下载",name,0,null);
          const handle = openEntry ? null : directory ? await directory.getFileHandle(name,{create:true}) : window.showSaveFilePicker && await showSaveFilePicker({suggestedName:name});
          const direct=await openTransfer({direction:"download",path},signal);
          const info=await direct(0,null,true);
          const total=Number(info.headers.get("x-total")), version=info.headers.get("x-version");
          progress("下载",name,0,total);
          const rid=crypto.randomUUID();
          const saveDownload=(offset,state)=>journal({rid,direction:"下载",path,name,total,offset,state,id:""});
          await saveDownload(0,"传输中");
          async function read(offset){
            const response=await direct(offset);
            if(response.headers.get("x-version")!==version) throw Error("源文件已更改");
            const reader=response.body.getReader();
            const chunk=new Uint8Array(Math.min(4*1024*1024,total-offset));
            let received=0;
            try {
              while(true){
                const {done,value}=await reader.read();
                if(done) break;
                chunk.set(value,received);
                received+=value.length;
                progress("下载",name,offset+received,total);
              }
            } finally { reader.releaseLock(); }
            if(received!==chunk.length) throw Error("下载分块长度错误");
            return chunk;
          }
          let offset=0, stream;
          try {
          if (!openEntry && !directory && !window.showSaveFilePicker) {
            if(total>4*1024**2) throw Error("大文件下载需要支持保存选择器的浏览器");
            const url=URL.createObjectURL(new Blob([await read(0)]));
            signal.throwIfAborted();
            const a=document.createElement("a");a.href=url;a.download=name;a.click();
            setTimeout(()=>URL.revokeObjectURL(url),30000);await saveDownload(total,"已完成");return;
          }

          const cache = await navigator.storage.getDirectory();
            const cacheName=await digest(encoder.encode(JSON.stringify([location.origin,path,version,total])));
            const parts=await cache.getDirectoryHandle(cacheName,{create:true});
            stream=openEntry ? await openEntry(total) : await handle.createWritable();
            while(offset<total) {
              signal.throwIfAborted();
              const chunkName=String(offset);
              const expected=Math.min(4*1024*1024,total-offset);
              const part=await parts.getFileHandle(chunkName,{create:true});
              const saved=await part.getFile();
              let bytes;
              if(saved.size===expected) bytes=new Uint8Array(await saved.arrayBuffer());
              else {
                bytes=await read(offset);
                if(bytes.length!==expected) throw Error("下载分块长度错误");
                const w=await part.createWritable(); await w.write(bytes); await w.close();
              }
              signal.throwIfAborted();
              await stream.write(bytes);
              offset+=bytes.length;
              progress("下载",name,offset,total);
              await saveDownload(offset,"传输中");
            }
            signal.throwIfAborted();
            await stream.close(); stream=null;await saveDownload(total,"已完成");
            await cache.removeEntry(cacheName,{recursive:true});
          } catch(e){await saveDownload(offset,"待续传");throw e;} finally { if(stream) await stream.abort(); }

  }
  function downloadFolder(path,name,_destination,signal){
    return downloadArchive([{path,name,kind:"dir"}],name+".tar",signal);
  }
  $("connect").onsubmit = e => {
    e.preventDefault();
    if (busy) return;
    login();
  };
  const sessionKey="xunzhan.connection.v1";
  function rememberSession(value){
    try {
      if(value) sessionStorage.setItem(sessionKey,value);
      else sessionStorage.removeItem(sessionKey);
    } catch { /* Storage may be disabled by browser settings. */ }
  }
  async function login(secret=$("secret").value) {
    busy=true;
    $("submit-login").disabled=true;
    $("login-status").textContent="正在验证密钥…";
    try {
      if (!crypto.subtle) throw Error("请通过 localhost 或 HTTPS 打开网页");
      key=await importSecret(secret);
      $("secret").value="";
      await list([]);
      rememberSession(secret);
      $("login").hidden=true;
      $("management").hidden=false;
      $("term-connect").disabled=false;
      shellCwd=null;
      $("status").textContent="已连接 "+location.host;
      selectPage();
      document.querySelector(".topbar nav a[aria-current]")?.focus();
    } catch(e) {
      key=null;
      if(e.message.includes("认证失败") || e.message.includes("密钥格式")) rememberSession(null);
      $("login-status").textContent=e.message;
      $("secret").focus();
    } finally {
      busy=false;
      $("submit-login").disabled=false;
    }
  }
  let dockerView = "containers", dashboardRevision = 0, changingDocker = false;
  let dockerRows = [], dockerPage = 0;
  const dockerPageSize = 50;
  const selectedDocker = new Set();
  const canDeleteDocker = item => dockerView==="images" || ["created","exited","dead"].includes(item.State);
  function dockerCheckbox(label){
    const box=document.createElement("input");
    box.type="checkbox";
    box.setAttribute("aria-label",label);
    return box;
  }
  let stateSort = 0;
  const stateOrder = ["running","restarting","paused","created","removing","exited","dead"];
  function stateRank(item) {
    const rank = stateOrder.indexOf(item.State);
    return rank < 0 ? stateOrder.length : rank;
  }
  async function refreshDashboard() {
    const server = !location.hash || location.hash === "#server";
    const version = ++dashboardRevision;
    if (!key || (!server && location.hash !== "#docker")) return;
    const note = $(server ? "server-note" : "docker-note");
    note.textContent = "正在读取…";
    try {
      const data = await call(key, server ? {op:"serverstatus"} : {op:"docker",action:dockerView});
      if (version !== dashboardRevision) return;
      if (server) {
        const minutes = Math.floor(Number(data.uptime)/60);
        $("server-host").textContent=data.host;
        $("server-kernel").textContent=data.kernel;
        $("server-uptime").textContent=Math.floor(minutes/1440)+" 天 "+Math.floor(minutes%1440/60)+" 小时 "+minutes%60+" 分";
        [1,5,15].forEach((period,index)=>{$("load-"+period).textContent=data.load[index] ?? "—";});
        const usedMemory=Number.isFinite(data.available)?data.memory-data.available:null;
        for(const [name,used,total] of [["memory",usedMemory,data.memory],["disk",data.diskUsed,data.disk]]){
          const valid=Number.isFinite(used) && used>=0 && total>0 && used<=total;
          const bar=$("server-"+name+"-bar");
          bar.hidden=!valid;
          const value=$("server-"+name+"-value");
          if(valid){
            bar.value=100*used/total;
            value.textContent=formatFileSize(used)+" / "+formatFileSize(total)+" · "+bar.value.toFixed(1)+"%";
          }else value.textContent="暂无数据";
        }
      } else {
        dockerRows=data;
        const available=new Set(data.filter(canDeleteDocker).map(item=>item.ID));
        for(const id of selectedDocker) if(!available.has(id))selectedDocker.delete(id);
        renderDocker();
      }
      note.textContent = "更新于 "+new Date().toLocaleTimeString("zh-CN");
    } catch(error) { if(version===dashboardRevision) note.textContent=error.message; }
  }
  function renderDocker() {
    const containers=dockerView==="containers";
    const query=$("docker-search").value.trim().toLowerCase();
    const fields=containers?["Names","Image","Status","Ports","ID"]:["Repository","Tag","ID"];
    const rows=dockerRows.filter(item=>fields.some(field=>String(item[field]||"").toLowerCase().includes(query)));
    if (containers && stateSort) {
      rows.sort((a,b)=>stateSort*(stateRank(a)-stateRank(b)) || a.Names.localeCompare(b.Names));
    }
    const pages=Math.max(1,Math.ceil(rows.length/dockerPageSize));
    dockerPage=Math.min(dockerPage,pages-1);
    $("docker-count").textContent=rows.length+" 条 · 第 "+(dockerPage+1)+" / "+pages+" 页";
    $("docker-prev").disabled=dockerPage===0;
    $("docker-next").disabled=dockerPage>=pages-1;
    const columns=containers?["名称","镜像","状态","端口","操作"]:["仓库","标签","镜像 ID","大小","操作"];
    const header=document.createElement("tr");
    const pageRows=rows.slice(dockerPage*dockerPageSize,(dockerPage+1)*dockerPageSize);
    const selectable=pageRows.filter(canDeleteDocker);
    const pickHead=document.createElement("th");
    pickHead.className="pick-col";
    const pickPage=dockerCheckbox("选择本页可删除项");
    pickHead.append(pickPage); header.append(pickHead);
    function syncSelection(){
      const count=selectable.filter(item=>selectedDocker.has(item.ID)).length;
      pickPage.disabled=!selectable.length || changingDocker;
      pickPage.checked=!!count && count===selectable.length;
      pickPage.indeterminate=!!count && count<selectable.length;
      $("docker-bulk").disabled=!selectedDocker.size || changingDocker;
      $("docker-selected-count").textContent=selectedDocker.size?"已选 "+selectedDocker.size+" 项":"";
      $("docker-bulk").setAttribute("aria-label","删除选中的 "+selectedDocker.size+" 项");
    }
    pickPage.onchange=()=>{
      for(const item of selectable) {
        if(pickPage.checked) selectedDocker.add(item.ID); else selectedDocker.delete(item.ID);
      }
      renderDocker();
    };
    for (const label of columns) {
      const th=document.createElement("th");
      if (containers && label==="状态") {
        th.setAttribute("aria-sort",stateSort===1?"ascending":stateSort===-1?"descending":"none");
        const sort=document.createElement("button");
        sort.type="button";
        sort.id="docker-state-sort";
        sort.title=stateSort===1?"反向排列容器状态":"按状态排列，运行中优先";
        sort.textContent="状态 "+(stateSort===1?"↑":stateSort===-1?"↓":"↕");
        sort.onclick=()=>{
          stateSort=stateSort===1?-1:1;
          dockerPage=0;
          renderDocker();
          $("docker-state-sort").focus({preventScroll:true});
        };
        th.append(sort);
      } else th.textContent=label;
      header.append(th);
    }
    $("docker-head").replaceChildren(header);
    const body=$("docker-body");body.replaceChildren();
    for(const item of pageRows){
      const row=body.insertRow();
      const pick=row.insertCell();pick.className="pick-col";
      const box=dockerCheckbox("选择 "+(item.Names || item.Repository+":"+item.Tag)+" "+item.ID.slice(-12));
      box.checked=selectedDocker.has(item.ID);
      box.disabled=changingDocker || !canDeleteDocker(item);
      box.onchange=()=>{
        if(box.checked) selectedDocker.add(item.ID); else selectedDocker.delete(item.ID);
        renderDocker();
      };
      pick.append(box);
      const values=containers?[item.Names,item.Image,item.Status,item.Ports]:[item.Repository,item.Tag,item.ID.replace(/^sha256:/,"").slice(0,12),item.Size];
      values.forEach((value,index)=>{
        const cell=row.insertCell();
        if (!containers && value==="<none>") {
          cell.className="docker-muted";
          cell.textContent=index===0?"未命名镜像":"无标签";
        } else cell.textContent=value||"—";
        if (containers && index===1 && /^sha256:[a-f0-9]{64}$/i.test(value)){
          cell.className="docker-id";cell.title=value;cell.textContent=value.slice(7,19);
        }
        if (!containers && index===2) { cell.className="docker-id"; cell.title=item.ID; }
      });
      const actions=row.insertCell();
      function button(action,label){
        const paths={start:"M6 4l14 8-14 8z",stop:"M5 5h14v14H5z",restart:"M20 5v6h-6 M20 11a8 8 0 1 0-1 6",save:"M12 3v12m-5-5 5 5 5-5 M4 16v4h16v-4",remove:"M3 6h18 M9 6V3h6v3 M6 6l1 15h10l1-15"};
        const el=document.createElement("button");
        const deleting=action==="remove" || action==="remove_image";
        el.className="docker-action"+(deleting?" danger":"");
        el.title=label+" · "+(item.Names || item.Repository+":"+item.Tag);
        el.setAttribute("aria-label",el.title);
        el.innerHTML='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="'+paths[deleting?"remove":action]+'"/></svg>';
        el.onclick=()=>dockerAction(action,label,item);actions.append(el);
      }
      if(containers){
        if(item.State==="running"){button("stop","停止");button("restart","重启");}
        else {button("start","启动");button("remove","删除");}
      } else {button("save","导出");button("remove_image","删除");}
    }
    if(!rows.length){const cell=body.insertRow().insertCell();cell.colSpan=columns.length+1;cell.textContent=query?"没有匹配项":containers?"暂无容器":"暂无镜像";}
    syncSelection();
  }
  $("docker-bulk").onclick=async()=>{
    if(changingDocker || !selectedDocker.size)return;
    const images=dockerView==="images";
    const targets=new Map(dockerRows.filter(item=>selectedDocker.has(item.ID) && canDeleteDocker(item)).map(item=>[item.ID,item]));
    const names=[...targets.values()].map(item=>(item.Names || item.Repository+":"+item.Tag)+" ["+item.ID.replace(/^sha256:/,"").slice(0,12)+"]");
    if(!targets.size || !window.confirm("删除选中的 "+targets.size+" 个"+(images?"镜像":"容器")+"？\n"+names.join("\n")))return;
    changingDocker=true;
    renderDocker();
    const failures=[];
    let completed=0;
    try {
      for(const [id,item] of targets){
        try {
          await call(key,{op:"docker",action:images?"remove_image":"remove",id});
          selectedDocker.delete(id);
          completed++;
        } catch(error){ failures.push((item.Names || id.slice(-12))+"："+error.message); }
      }
      await refreshDashboard();
      $("docker-note").textContent="已删除 "+completed+" 项"+(failures.length?"；失败 "+failures.length+" 项："+failures.join("；"):"");
    } finally { changingDocker=false;renderDocker(); }
  };
  async function dockerAction(action,label,item={}) {
    if(changingDocker)return;
    const name=item.Names || (item.Repository ? item.Repository+":"+item.Tag : "");
    let path="";
    if(action==="load" || action==="save"){
      path=window.prompt(action==="load"?"服务器上的镜像 tar 文件路径":"服务器上的新 tar 文件路径");
      if(!path?.trim()) return;
    } else if(!window.confirm(label+"容器或镜像「"+name+"」？")) return;
    changingDocker=true;
    $("docker-note").textContent="正在"+label+"…";
    try{
      await call(key,{op:"docker",action,id:item.ID || "",path:path.trim()});
      await refreshDashboard();
    }catch(error){$("docker-note").textContent=label+"失败："+error.message;}
    finally{changingDocker=false;renderDocker();}
  }
  for(const view of ["containers","images"]){
    $("docker-"+view).onclick=()=>{
      if(changingDocker)return;
      selectedDocker.clear();
      dockerView=view;
      dockerRows=[]; dockerPage=0; $("docker-search").value="";
      renderDocker();
      for(const tab of ["containers","images"]) $("docker-"+tab).setAttribute("aria-pressed",String(view===tab));
      $("docker-load").hidden=view!=="images";
      $("image-drop").hidden=view!=="images";
      $("docker-head").replaceChildren();$("docker-body").replaceChildren();refreshDashboard();
    };
  }
  async function importImageFiles(files){
    if(!files.length) return;
    const result=$("image-result");
    if(changingDocker || busy){result.textContent="请等待当前操作完成";return;}
    changingDocker=true;
    busy=true;
    $("image-pick").disabled=true;
    const reports=[];
    try {
      for(const file of files){
        let staging;
        try {
          if(!file.size || file.size>10*1024**3) throw Error("请选择非空且不超过 10 GiB 的镜像归档");
          const folder=".image-import-"+crypto.randomUUID();
          await call(key,{op:"mkdir",path:folder});
          staging=folder;
          const path=[folder,"image.tar"];
          result.textContent=[...reports,"正在上传 "+file.name].join("\n");
          await uploadFile(file,path,undefined,false);
          progress("导入镜像",file.name,0,null);
          result.textContent=[...reports,"Docker 正在导入 "+file.name].join("\n");
          const loaded=await call(key,{op:"docker",action:"load",path:path.join("/")});
          reports.push(file.name+" · "+(loaded || "导入完成"));
        } catch(error){reports.push(file.name+" · 失败："+error.message);}
        finally {
          if(staging){
            try { await call(key,{op:"delete",path:staging,recursive:true}); }
            catch(error){ reports.push("临时目录 "+staging+" 清理失败："+error.message); }
          }
        }
        result.textContent=reports.join("\n");
      }
      if(location.hash==="#docker") await refreshDashboard();
    } finally {
      $("transfer").hidden=true;
      changingDocker=false;
      busy=false;
      $("image-pick").disabled=false;
    }
  }
  const imageDrop=$("image-drop");
  imageDrop.ondragover=event=>{
    if(!event.dataTransfer.types.includes("Files"))return;
    event.preventDefault();imageDrop.classList.add("dragging");
  };
  imageDrop.ondragleave=event=>{if(!imageDrop.contains(event.relatedTarget))imageDrop.classList.remove("dragging");};
  imageDrop.ondrop=event=>{
    event.preventDefault();imageDrop.classList.remove("dragging");
    importImageFiles(Array.from(event.dataTransfer.files));
  };
  $("image-pick").onclick=()=>$("image-files").click();
  $("image-files").onchange=event=>{
    const files=Array.from(event.target.files);
    event.target.value="";
    importImageFiles(files);
  };
  $("docker-search").oninput=()=>{selectedDocker.clear();dockerPage=0;renderDocker();};
  $("docker-prev").onclick=()=>{dockerPage--;renderDocker();};
  $("docker-next").onclick=()=>{dockerPage++;renderDocker();};
  $("docker-load").onclick=()=>dockerAction("load","导入");
  $("server-refresh").onclick=$("docker-refresh").onclick=refreshDashboard;
  let nginxRevision=0;
  async function listNginx(){
    const revision=++nginxRevision;
    const note=$("nginx-note");
    note.textContent="正在读取配置目录…";
    const list=document.createDocumentFragment(), errors=[];
    for(const [dir,accept] of [
      ["etc/nginx",name=>name==="nginx.conf"],
      ["etc/nginx/conf.d",name=>name.endsWith(".conf")],
      ["etc/nginx/sites-available",()=>true]
    ]){
      const group=document.createElement("div");
      group.className="conf-group";
      const heading=document.createElement("h3");
      heading.textContent="/"+dir;
      group.append(heading);
      try {
        let after=null;
        do {
          const page=await call(key,{op:"page",path:dir,after,hide_hidden:true});
          if(revision!==nginxRevision)return;
          for(const entry of page.entries){
            if(entry.kind!=="file" || !accept(entry.name))continue;
            const path=dir+"/"+entry.name;
            const button=control(entry.name,()=>editTextFile(path));
            button.title="编辑 /"+path;
            const row=document.createElement("div");
            row.className="conf-file";
            const remove=control("",async()=>{
              if(!window.confirm("删除配置文件 /"+path+"？此操作不可撤销。"))return;
              await call(key,{op:"delete",path,recursive:false});
              await listNginx();
            });
            remove.className="conf-remove";
            remove.title="删除 /"+path;
            remove.setAttribute("aria-label",remove.title);
            remove.innerHTML='<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 6h18M9 6V3h6v3M6 6l1 15h10l1-15M10 10v7m4-7v7"/></svg>';
            row.append(button,remove);
            group.append(row);
            if(!group.parentNode) list.append(group);
          }
          after=page.next;
        }while(after);
      }catch(error){errors.push("/"+dir+"："+error.message);}
    }
    if(revision!==nginxRevision)return;
    note.textContent=errors.join("\n") || (list.childNodes.length?"":"没有可编辑的配置文件");
    $("nginx-list").replaceChildren(list);
  }
  $("nginx-refresh").onclick=()=>run(listNginx);
  $("nginx-new").onclick=()=>run(async()=>{
    const name=localName("新配置文件名（保存在 /etc/nginx/conf.d）",[]);
    if(name)editor("etc/nginx/conf.d/"+(name.endsWith(".conf")?name:name+".conf"),"create");
  });
  for(const reload of [false,true]){
    $(reload?"nginx-reload":"nginx-check").onclick=()=>run(async()=>{
      if(reload && !confirm("检查当前配置，并将它应用到运行中的 Nginx？"))return;
      ++nginxRevision;
      try{
        const result=await call(key,{op:"nginxcheck",reload});
        $("nginx-note").textContent=(reload?"已重载 Nginx":"配置检查通过")+"\n"+result.message;
      }catch(error){$("nginx-note").textContent=error.message;throw error;}
    });
  }
  const browseHistory=[];
  let browseIndex=-1, browseRequest=0;
  async function browse(raw,index=null){
    const request=++browseRequest;
    try{
      const input=raw.trim();
      const url=new URL(/^[a-z][a-z0-9+.-]*:/i.test(input)?input:"https://"+input);
      if(!["http:","https:"].includes(url.protocol)) throw Error("请输入 HTTP 或 HTTPS 地址");
      $("browse-note").textContent="服务器正在读取网页…";
      const page=await call(key,{op:"browse",url:url.href});
      if(request!==browseRequest)return;
      const fragment=window.DOMPurify.sanitize(page.html,{RETURN_DOM_FRAGMENT:true,ALLOWED_TAGS:"p br hr h1 h2 h3 h4 h5 h6 ul ol li pre code blockquote strong em b i table thead tbody tr th td article section div span a".split(" "),ALLOWED_ATTR:["href"]});
      $("browse-page").replaceChildren(fragment);
      if(index===null){browseHistory.splice(browseIndex+1);browseIndex=browseHistory.push(page.url)-1;}
      else {browseIndex=index;browseHistory[index]=page.url;}
      $("browse-url").value=page.url;
      $("browse-note").textContent=page.title+" · HTTP "+page.status;
      $("browse-back").disabled=browseIndex<=0;
      $("browse-next").disabled=browseIndex>=browseHistory.length-1;
      $("browse-refresh").disabled=false;
      $("browse-page").scrollTop=0;
    }catch(error){if(request===browseRequest)$("browse-note").textContent="打开失败："+error.message;}
  }
  $("browse-form").onsubmit=e=>{e.preventDefault();browse($("browse-url").value);};
  $("browse-back").onclick=()=>browse(browseHistory[browseIndex-1],browseIndex-1);
  $("browse-next").onclick=()=>browse(browseHistory[browseIndex+1],browseIndex+1);
  $("browse-refresh").onclick=()=>browse(browseHistory[browseIndex],browseIndex);
  $("browse-page").onclick=e=>{const link=e.target.closest("a[href]");if(link){e.preventDefault();browse(link.href);}};
  const remoteStart=$("interactive-start"), remoteStop=$("interactive-stop");
  const remoteScreen=$("interactive-screen"), remoteNote=$("interactive-note");
  let remoteClient=null, remoteGeneration=0;
  const remoteView=$("interactive-view"), remoteSize=$("interactive-size");
  function setExpanded(expanded){
    remoteView.classList.toggle("expanded",expanded);
    remoteSize.title=expanded?"还原浏览器":"放大浏览器";
    remoteSize.setAttribute("aria-label",remoteSize.title);
    $("interactive-size-path").setAttribute("d",expanded?
      "M3 9h6V3m6 0v6h6M9 21v-6H3m12 6v-6h6":
      "M9 3H3v6m12-6h6v6M3 15v6h6m12-6v6h-6");
  }
  function restoreSize(){
    setExpanded(false);
    if(document.fullscreenElement===remoteView)document.exitFullscreen().catch(()=>{});
  }
  remoteSize.onclick=()=>{
    if(remoteView.classList.contains("expanded"))restoreSize();
    else{
      setExpanded(true);
      remoteView.requestFullscreen?.().catch(()=>{}); // Embedded clients can use the viewport layout.
    }
    remoteClient?.focus();
  };
  document.addEventListener("fullscreenchange",()=>setExpanded(document.fullscreenElement===remoteView));
  window.addEventListener("keydown",event=>{
    if(event.key==="Escape" && remoteView.classList.contains("expanded")){
      event.stopImmediatePropagation();
      restoreSize();
    }
  },true);
  function endRemote(message){
    restoreSize();
    remoteSize.hidden=true;
    ++remoteGeneration;
    const client=remoteClient;
    remoteClient=null;
    client?.disconnect();
    remoteScreen.replaceChildren();
    remoteScreen.hidden=remoteStop.hidden=true;
    remoteStart.disabled=false;
    $("browse-form").hidden=false;
    $("browse-page").hidden=$("browse-note").hidden=false;
    remoteNote.textContent=message;
  }
  async function browserKeys(secret, ticket){
    const derive=(direction,usage)=>crypto.subtle.deriveKey({
      name:"HKDF", hash:"SHA-256", salt:hexBytes(ticket),
      info:encoder.encode("api-ssh/v1/browser/"+direction)
    },secret,{name:"AES-GCM",length:256},false,[usage]);
    return Promise.all([derive("c2s","encrypt"),derive("s2c","decrypt")]);
  }
  // noVNC accepts a WebSocket-like channel. Queue work in both directions
  // to preserve RFB byte order while Web Crypto operates asynchronously.
  function encryptedBrowserSocket(endpoint,[sendKey,receiveKey]){
    const socket=new WebSocket(endpoint,"rfb.aesgcm.v1");
    socket.binaryType="arraybuffer";
    let sent=0n,received=0n,failed=false;
    let sendQueue=Promise.resolve(),receiveQueue=Promise.resolve();
    function nonce(counter){
      const iv=new Uint8Array(12);
      new DataView(iv.buffer).setBigUint64(4,counter);
      return iv;
    }
    function fail(){
      if(failed)return;
      failed=true;
      socket.close(4001,"Frame authentication failed");
    }
    const channel={
      binaryType:"arraybuffer",onopen:null,onmessage:null,onerror:null,onclose:null,
      get protocol(){return socket.protocol;},
      get readyState(){return socket.readyState;},
      close(){socket.close();},
      send(bytes){
        // noVNC recycles its send buffer as soon as send() returns.
        const plain=bytes.slice();
        sendQueue=sendQueue.then(async()=>{
          if(failed||socket.readyState!==WebSocket.OPEN)return;
          const iv=nonce(sent++);
          const sealed=await crypto.subtle.encrypt({name:"AES-GCM",iv},sendKey,plain);
          const frame=new Uint8Array(12+sealed.byteLength);
          frame.set(iv);
          frame.set(new Uint8Array(sealed),12);
          socket.send(frame);
        }).catch(fail);
      }
    };
    socket.onopen=e=>channel.onopen?.(e);
    socket.onerror=e=>channel.onerror?.(e);
    socket.onclose=e=>receiveQueue.then(()=>channel.onclose?.(e));
    socket.onmessage=e=>{
      receiveQueue=receiveQueue.then(async()=>{
        if(failed)return;
        const frame=new Uint8Array(e.data),iv=nonce(received);
        if(frame.length<28 || !iv.every((v,i)=>v===frame[i]))throw Error("画面帧序号无效");
        const data=await crypto.subtle.decrypt({name:"AES-GCM",iv},receiveKey,frame.subarray(12));
        received++;
        channel.onmessage?.({data});
      }).catch(fail);
    };
    return channel;
  }
  remoteStart.onclick=async()=>{
    const generation=++remoteGeneration;
    remoteStart.disabled=true;
    remoteStop.hidden=false;
    remoteNote.textContent="正在启动服务器浏览器…";
    try{
      if(!window.isSecureContext)throw Error("请通过 HTTPS 或本机 SSH 隧道打开管理页面");
      const input=$("browse-url").value.trim();
      const url=input?new URL(/^[a-z][a-z0-9+.-]*:/i.test(input)?input:"https://"+input):null;
      if(url && !["https:","http:"].includes(url.protocol))throw Error("请输入 HTTP 或 HTTPS 网址");
      const {default:RFB}=await import("/file-viewer/remote-vnc/core/rfb.js");
      if(generation!==remoteGeneration)return;
      const {session}=await call(key,{op:"browsersession",url:url?.href||""});
      if(generation!==remoteGeneration)return;
      const endpoint=new URL("/v1/browser",location.href);
      endpoint.protocol=location.protocol==="https:"?"wss:":"ws:";
      endpoint.searchParams.set("s",session);
      remoteScreen.hidden=false;
      $("browse-form").hidden=$("browse-page").hidden=$("browse-note").hidden=true;
      const keys=await browserKeys(key,session);
      if(generation!==remoteGeneration)return;
      const transport=encryptedBrowserSocket(endpoint.href,keys);
      let client;
      try{client=new RFB(remoteScreen,transport);}
      catch(error){transport.close();throw error;}
      remoteClient=client;
      client.scaleViewport=true;
      client.addEventListener("connect",()=>{
        if(remoteClient!==client)return;
        remoteSize.hidden=false;
        remoteNote.textContent="交互中 · 可在下方地址栏切换网站。会话最长 1 小时。";
        client.focus();
      });
      client.addEventListener("disconnect",()=>{
        if(remoteClient===client)endRemote("连接已关闭。可重新打开交互浏览器。");
      });
    }catch(error){
      if(generation===remoteGeneration)endRemote("打开失败："+error.message);
    }
  };
  remoteStop.onclick=()=>endRemote("会话已结束。");
  window.addEventListener("pagehide",()=>endRemote("会话已结束。"));
  const pathForm = document.createElement("form");
  pathForm.id = "file-path-form";
  const pathInput = document.createElement("input");
  pathInput.id = "file-path-input";
  pathInput.setAttribute("aria-label", "输入目录路径");
  pathInput.placeholder = "输入目录路径，按 Enter 跳转";
  const pathButton = document.createElement("button");
  pathButton.type = "submit";
  pathButton.className = "conf-icon";
  pathButton.title = "跳转目录";
  pathButton.setAttribute("aria-label", "跳转目录");
  pathButton.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 12h16m-6-6 6 6-6 6"/></svg>';
  pathForm.append(pathInput, pathButton);
  document.querySelector("#file-panel > .row").append(pathForm);
  const pathHints = document.createElement("datalist");
  pathHints.id = "file-path-hints";
  pathInput.setAttribute("list", pathHints.id);
  pathForm.append(pathHints);
  let completionRevision = 0;
  pathInput.addEventListener("input", () => {
    completionRevision++;
    pathHints.replaceChildren();
  });
  pathInput.addEventListener("keydown", async event => {
    if (event.key !== "Tab" || event.shiftKey) return;
    event.preventDefault();
    const raw = pathInput.value;
    const revision = ++completionRevision;
    try {
      const slash = raw.lastIndexOf("/");
      const prefix = slash < 0 ? "" : raw.slice(0, slash + 1);
      const fragment = raw.slice(slash + 1);
      const home = homeLabel.replace(/\/$/, "");
      const clean = prefix === home + "/" ? "/" :
        prefix.startsWith(home + "/") ? prefix.slice(home.length) : prefix;
      const parts = clean.startsWith("/") || clean.startsWith("~") ? [] : [...current];
      for (const part of clean.replace(/^~(?=\/|$)/, "").split("/")) {
        if (part === "..") parts.pop();
        else if (part && part !== ".") parts.push(part);
      }
      const matches = [];
      let after = null;
      do {
        const page = await call(key, {op:"home", path:parts.join("/") || ".", after,
          hide_hidden:!fragment.startsWith(".") && !$("show-hidden").checked});
        for (const entry of page.entries) {
          if (entry.kind === "dir" && entry.name.startsWith(fragment)) matches.push(entry.name);
        }
        after = page.next;
      } while (after && revision === completionRevision);
      if (revision !== completionRevision || pathInput.value !== raw) return;
      pathHints.replaceChildren(...matches.map(name => {
        const option = document.createElement("option");
        option.value = prefix + name + "/";
        return option;
      }));
      if (!matches.length) { $("status").textContent = "没有匹配的目录"; return; }
      let common = matches[0];
      for (const name of matches) {
        while (!name.startsWith(common)) common = common.slice(0, -1);
      }
      pathInput.value = prefix + common + (matches.length === 1 ? "/" : "");
      pathInput.setSelectionRange(pathInput.value.length, pathInput.value.length);
      $("status").textContent = matches.length === 1 ? "目录已补齐" : "匹配目录：" + matches.join("、");
    } catch (error) {
      if (revision === completionRevision) $("status").textContent = "目录补全失败：" + error.message;
    }
  });
  pathForm.onsubmit = event => {
    event.preventDefault();
    run(async () => {
      const raw = pathInput.value.trim();
      if (!raw) return;
      const home = homeLabel.replace(/\/$/, "");
      const clean = raw === home ? "/" : raw.startsWith(home + "/") ? raw.slice(home.length) : raw;
      const parts = clean.startsWith("/") || clean.startsWith("~") ? [] : [...current];
      for (const part of clean.replace(/^~(?=\/|$)/, "").split("/")) {
        if (part === "..") parts.pop();
        else if (part && part !== ".") parts.push(part);
      }
      await list(parts);
      for (let depth = 0; depth < parts.length; depth++) {
        const parent = parts.slice(0, depth), id = parent.join("/");
        if (!tree.has(id)) await loadBranch(parent);
        while (!tree.get(id).some(entry => entry.name === parts[depth]) && cursors.get(id)) {
          await loadBranch(parent, cursors.get(id));
        }
        expanded.add(id);
      }
      drawTree();
      const selected = $("tree").querySelector('[aria-current="location"]');
      if (selected) {
        const panel = $("tree");
        panel.scrollTop += selected.getBoundingClientRect().top -
          panel.getBoundingClientRect().top - panel.clientHeight / 2;
      }
    });
  };
  const searchForm = document.createElement("form");
  searchForm.id = "file-search-form";
  const searchInput = document.createElement("input");
  searchInput.placeholder = "文件名，支持 * 和 ?";
  searchInput.setAttribute("aria-label", "搜索文件名");
  searchInput.required = true;
  const searchButton = document.createElement("button");
  searchButton.type = "submit";
  searchButton.className = "conf-icon";
  searchButton.title = "查找文件";
  searchButton.setAttribute("aria-label", "查找文件");
  searchButton.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10" cy="10" r="6"/><path d="m15 15 6 6"/></svg>';
  const searchPath = document.createElement("input");
  searchPath.id = "file-search-path";
  searchPath.placeholder = "搜索路径，默认当前目录";
  searchPath.setAttribute("aria-label", "搜索起始目录");
  searchForm.append(searchPath, searchInput, searchButton);
  document.querySelector("#file-panel > .row").append(searchForm);
  const searchResults = document.createElement("dialog");
  searchResults.className = "pg-edit-dialog";
  searchResults.setAttribute("aria-label", "文件搜索结果");
  const searchClose = document.createElement("button");
  searchClose.type = "button";
  searchClose.textContent = "关闭";
  searchClose.onclick = () => searchResults.close();
  const searchNote = document.createElement("p");
  searchNote.setAttribute("role", "status");
  const searchList = document.createElement("div");
  searchResults.append(searchClose, searchNote, searchList);
  document.body.append(searchResults);
  let searchController;
  searchResults.addEventListener("close", () => searchController?.abort());
  searchForm.onsubmit = async event => {
    event.preventDefault();
    searchController?.abort();
    const controller = new AbortController();
    searchController = controller;
    const requestedPath = searchPath.value.trim();
    const home = homeLabel.replace(/\/$/, "");
    const cleanPath = requestedPath === home ? "/" :
      requestedPath.startsWith(home + "/") ? requestedPath.slice(home.length) : requestedPath;
    const base = cleanPath.startsWith("/") || cleanPath.startsWith("~") ? [] : [...current];
    for (const part of cleanPath.replace(/^~(?=\/|$)/, "").split("/")) {
      if (part === "..") base.pop();
      else if (part && part !== ".") base.push(part);
    }
    const query = searchInput.value.trim().toLocaleLowerCase();
    if (!query) return;
    const wildcard = /[*?]/.test(query);
    const pattern = wildcard ? new RegExp("^" + Array.from(query, character =>
      character === "*" ? ".*" : character === "?" ? "." :
        character.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
    ).join("") + "$", "iu") : null;
    const matchesName = name => pattern ? pattern.test(name) : name.toLocaleLowerCase().includes(query);
    const pending = [base], start = Date.now();
    let found = 0, visited = 0, skipped = 0;
    searchList.replaceChildren();
    searchNote.textContent = "正在搜索 /" + base.join("/") + "…";
    searchResults.showModal();
    try {
      while (pending.length && found < 200 && visited < 20000 && Date.now() - start < 30000) {
        const path = pending.shift();
        let after = null;
        do {
          controller.signal.throwIfAborted();
          let page;
          try {
            page = await call(key, {op:"home", path:path.join("/") || ".", after,
              hide_hidden:!$("show-hidden").checked}, "", controller.signal);
          } catch (error) {
            if (controller.signal.aborted) throw error;
            if (visited === 0 && path.join("/") === base.join("/")) throw error;
            skipped++; break;
          }
          for (const entry of page.entries) {
            visited++;
            const child = [...path, entry.name];
            if (entry.kind === "dir") pending.push(child);
            if (entry.kind === "file" && matchesName(entry.name)) {
              const link = document.createElement("button");
              link.type = "button";
              link.className = "file-search-result";
              link.textContent = "/" + child.join("/");
              link.title = "打开所在目录";
              link.onclick = () => {
                searchResults.close();
                pathInput.value = "/" + path.join("/");
                pathForm.requestSubmit();
              };
              searchList.append(link);
              found++;
              if (found >= 200) break;
            }
          }
          after = page.next;
        } while (after && found < 200 && visited < 20000 && Date.now() - start < 30000);
        searchNote.textContent = "已检查 " + visited + " 项，找到 " + found + " 个文件";
      }
      const limited = pending.length || found >= 200 || visited >= 20000 || Date.now()-start >= 30000;
      searchNote.textContent = "/" + base.join("/") + " · 找到 " + found + " 个文件" + (limited ? "，已达搜索上限，请缩小目录范围" : "") +
        (skipped ? "；跳过 " + skipped + " 个无法读取的目录" : "");
    } catch (error) {
      if (!controller.signal.aborted) searchNote.textContent = "搜索失败：" + error.message;
    }
  };
  const treePanel = document.querySelector('#files nav[aria-label="目录树"]');
  const treeLayoutStyle = document.createElement("style");
  treeLayoutStyle.textContent = '#files nav[aria-label="目录树"]{display:flex;flex-direction:column;height:var(--file-tree-height,calc(100dvh - 100px));min-height:180px}#files .tree-heading{flex:none}#files #tree{flex:1;min-height:0;max-height:none;overflow:auto;overscroll-behavior:contain}';
  treeLayoutStyle.textContent += '#file-panel{display:flex;flex-direction:column;height:var(--file-panel-height,calc(100dvh - 100px));min-height:240px}#file-panel>.row,#file-panel>#crumbs,#file-path-form,#more{flex:none}#file-panel>.scroll-table{flex:1;min-height:0;overflow:auto;overscroll-behavior:contain}#file-panel thead th{position:sticky;top:0;z-index:1;background:#f4f7fd}#file-path-form{display:flex;gap:8px;margin:0 0 0 auto;flex:1 1 220px;max-width:420px}#file-panel>.row:first-of-type{flex-wrap:wrap}#file-path-input{flex:1;min-width:0;padding:7px 10px;border:1px solid #d4deec;border-radius:6px}';
  treeLayoutStyle.textContent += '#file-search-form{display:flex;gap:6px;flex:2 1 340px;max-width:560px;margin-left:0}#file-search-form input{flex:1;min-width:0;border:1px solid #d4deec;border-radius:6px;padding:6px 10px}.file-search-result{display:block;width:100%;text-align:left;overflow-wrap:anywhere;margin:5px 0;padding:8px 10px;background:#f6f8fc;border:1px solid #e2e8f2;border-radius:6px}dialog[aria-label="文件搜索结果"]{max-height:80dvh;overflow:auto}';
  document.head.append(treeLayoutStyle);
  function sizeFileTree(){
    if ($("files").hidden) return;
    const top = treePanel.getBoundingClientRect().top;
    const filePanel = $("file-panel");
    const available = window.visualViewport?.height || window.innerHeight;
    filePanel.style.setProperty("--file-panel-height", Math.max(240, available - filePanel.getBoundingClientRect().top - 12) + "px");
    treePanel.style.setProperty("--file-tree-height", Math.max(180, available - top - 12) + "px");
  }
  window.addEventListener("resize", sizeFileTree);
  window.visualViewport?.addEventListener("resize", sizeFileTree);
  new ResizeObserver(sizeFileTree).observe(document.querySelector(".topbar"));
  function selectPage() {
    const records=location.hash==="#transfers";
    $("upload-records").hidden=!records;
    if(records && key) reloadRecords().catch(e=>$("status").textContent=e.message);
    const shell = location.hash === "#shell";
    const conversation = location.hash === "#playground";
    $("shell").hidden = !shell;
    $("playground").hidden = !conversation;
    const server=!location.hash || location.hash==="#server", docker=location.hash==="#docker", nginx=location.hash==="#nginx";
    const browser=location.hash==="#browser";
    if(!browser && remoteView.classList.contains("expanded"))restoreSize();
    $("browser").hidden=!browser;
    $("nginx").hidden=!nginx;
    if(nginx && key)listNginx();
    $("server").hidden=!server; $("docker").hidden=!docker;
    $("files").hidden = shell||records||conversation||server||docker||nginx||browser;
    refreshDashboard();
    const page = browser?"#browser":nginx?"#nginx":server?"#server":docker?"#docker":records?"#transfers":shell?"#shell":conversation?"#playground":"#files";
    for (const link of document.querySelectorAll(".topbar nav a")) {
      if (link.hash === page) link.setAttribute("aria-current", "page");
      else link.removeAttribute("aria-current");
    }
    if (conversation && key) playground?.open();
    requestAnimationFrame(sizeFileTree);
  }
  window.addEventListener("hashchange", selectPage);
  selectPage();
  const shellInput = $("shell-command");
  const form = $("shell-form");
  const log = $("term-log");
  const screen = document.querySelector(".term-screen");
  const xtermEl = $("term-xterm");
  let terminal, fitAddon, socket, c2sKey, s2cKey, sendCounter = 0, recvCounter = 0, live = false, sendQueue = Promise.resolve();
  let shellCwd = null;
  function terminalLine(text, style = "") {
    const line = document.createElement("pre");
    line.className = style;
    line.textContent = text.trimEnd();
    log.append(line);
    while (log.childElementCount > 500) log.firstElementChild.remove();
    log.parentElement.scrollTop = log.parentElement.scrollHeight;
  }
  function hexBytes(hex) {
    return Uint8Array.from(hex.match(/../g), pair => parseInt(pair, 16));
  }
  function initTerminal() {
    terminal = new Terminal({
      cursorBlink: true,
      fontFamily: "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace",
      fontSize: 14,
      scrollback: 5000,
      theme: {background: "#182338", foreground: "#e8edfa", cursor: "#8de5c6", selectionBackground: "#33507a"}
    });
    fitAddon = new FitAddon.FitAddon();
    terminal.loadAddon(fitAddon);
    terminal.open(xtermEl);
    terminal.onData(data => sendPlain(1, encoder.encode(data)));
    terminal.onResize(({cols, rows}) => {
      if (!socket || socket.readyState !== WebSocket.OPEN) return;
      const payload = new Uint8Array(5);
      payload[0] = 2;
      const view = new DataView(payload.buffer);
      view.setUint16(1, cols); view.setUint16(3, rows);
      sendFrame(payload);
    });
  }
  function terminalView(active) {
    live = active;
    form.hidden = active;
    log.hidden = active;
    xtermEl.hidden = !active;
    screen.classList.toggle("live", active);
    $("term-connect").disabled = active || !key;
    $("term-end").disabled = !active;
    $("term-single").hidden = active;
    $("term-preset").hidden = true;
    if (active) {
      if (!terminal) initTerminal();
      requestAnimationFrame(() => { fitAddon.fit(); terminal.focus(); });
    } else {
      shellInput.focus();
    }
  }
  function sendFrame(plain) {
    sendQueue = sendQueue.then(async () => {
      if (!socket || socket.readyState !== WebSocket.OPEN) return;
      const counter = sendCounter++;
      const iv = new Uint8Array(12);
      new DataView(iv.buffer).setBigUint64(4, BigInt(counter));
      const sealed = new Uint8Array(await crypto.subtle.encrypt({name: "AES-GCM", iv}, c2sKey, plain));
      const frame = new Uint8Array(12 + sealed.length);
      frame.set(iv); frame.set(sealed, 12);
      socket.send(frame);
    }).catch(() => {});
  }
  function sendPlain(type, bytes) {
    const plain = new Uint8Array(1 + bytes.length);
    plain[0] = type; plain.set(bytes, 1);
    sendFrame(plain);
  }
  async function openFrame(buffer) {
    const bytes = new Uint8Array(buffer);
    if (bytes.length < 28) throw Error("帧长度不足");
    const expected = new Uint8Array(12);
    new DataView(expected.buffer).setBigUint64(4, BigInt(recvCounter));
    if (bytes.subarray(0, 12).some((value, index) => value !== expected[index])) throw Error("帧序号错误");
    const plain = new Uint8Array(await crypto.subtle.decrypt({name: "AES-GCM", iv: bytes.subarray(0, 12)}, s2cKey, bytes.subarray(12)));
    recvCounter++;
    return plain;
  }
  function terminalFrame(plain) {
    if (!plain.length) return;
    if (plain[0] === 1) {
      terminal.write(plain.subarray(1));
    } else if (plain[0] === 2) {
      const code = plain.length >= 5 ? new DataView(plain.buffer, plain.byteOffset + 1, 4).getInt32(0) : -1;
      terminal.write("\r\n\x1b[2m[会话结束，退出码 " + code + "]\x1b[0m\r\n");
      endTerminal();
    } else if (plain[0] === 3) {
      terminal.write("\r\n\x1b[31m" + decoder.decode(plain.subarray(1)) + "\x1b[0m\r\n");
      endTerminal();
    }
  }
  function endTerminal() {
    const sock = socket;
    socket = null;
    if (sock && sock.readyState <= WebSocket.OPEN) { try { sock.close(); } catch {} }
    if (live) { terminalView(false); terminalLine("会话已结束", "term-meta"); }
  }
  async function connectTerminal() {
    if (!key || live) return;
    $("term-connect").disabled = true;
    try {
      const {session, salt} = await call(key, {op: "terminal"});
      const derive = info => crypto.subtle.deriveKey(
        {name: "HKDF", hash: "SHA-256", salt: hexBytes(salt), info: encoder.encode(info)},
        key, {name: "AES-GCM", length: 256}, false, ["encrypt", "decrypt"]);
      c2sKey = await derive("api-ssh/v1/term/c2s");
      s2cKey = await derive("api-ssh/v1/term/s2c");
      sendCounter = recvCounter = 0;
      sendQueue = Promise.resolve();
      const scheme = location.protocol === "https:" ? "wss" : "ws";
      if (terminal) terminal.reset();
      socket = new WebSocket(scheme + "://" + location.host + "/v1/term?s=" + encodeURIComponent(session));
      const activeSocket = socket;
      let receiveQueue = Promise.resolve();
      socket.binaryType = "arraybuffer";
      socket.onopen = () => {
        terminalView(true);
        const hello = new Uint8Array(5);
        hello[0] = 0;
        const view = new DataView(hello.buffer);
        view.setUint16(1, terminal.cols); view.setUint16(3, terminal.rows);
        sendFrame(hello);
      };
      socket.onmessage = event => {
        receiveQueue = receiveQueue.then(async () => {
          if (socket !== activeSocket) return;
          const plain = await openFrame(event.data);
          if (socket === activeSocket) terminalFrame(plain);
        }).catch(error => {
          if (socket !== activeSocket) return;
          endTerminal();
          terminalLine("终端数据校验失败：" + error.message, "term-error");
        });
      };
      socket.onclose = () => {
        receiveQueue.then(() => {
          if (socket !== activeSocket) return;
          socket = null;
          if (live) { terminalView(false); terminalLine("终端连接已断开", "term-error"); }
        });
      };
      socket.onerror = () => {};
    } catch (error) {
      terminalLine(error.message, "term-error");
      $("term-connect").disabled = !key;
    }
  }
  let pastingTerminal = false;
  xtermEl.addEventListener("contextmenu", async event => {
    if (!live || !terminal) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    if (pastingTerminal) return;
    pastingTerminal = true;
    const activeSocket = socket;
    try {
      const text = await navigator.clipboard.readText();
      if (!text || !live || socket !== activeSocket) return;
      terminal.focus();
      terminal.paste(text);
    } catch {
      $("status").textContent = "无法读取剪贴板，请允许剪贴板权限，或使用 Ctrl+Shift+V / ⌘V 粘贴";
    } finally {
      pastingTerminal = false;
    }
  }, true);
  // Clicking anywhere in the terminal panel should focus the terminal input.
  screen.addEventListener("click", () => {
    if (live && terminal) terminal.focus();
  });
  window.addEventListener("resize", () => { if (live && fitAddon) fitAddon.fit(); });
  window.addEventListener("beforeunload", () => { try { socket?.close(); } catch {} });
  $("term-connect").onclick = () => connectTerminal();
  $("term-end").onclick = () => endTerminal();
  $("term-single").onclick = () => {
    const menu = $("term-preset");
    menu.hidden = !menu.hidden;
    $("term-single").setAttribute("aria-expanded", String(!menu.hidden));
    if (!menu.hidden) menu.focus();
  };
  $("term-preset").onchange = event => {
    if (!event.target.value) return;
    shellInput.value = event.target.value;
    event.target.value = "";
    form.requestSubmit();
  };
  form.onsubmit = async event => {
    event.preventDefault();
    const command = shellInput.value.trim();
    if (!key || !command || shellInput.disabled || form.hidden) return;
    const dirtag = shellCwd ? " [" + shellCwd + "]" : "";
    terminalLine("shell" + dirtag + " $ " + command);
    shellInput.value = "";
    shellInput.disabled = $("term-preset").disabled = true;
    try {
      const result = await call(key, {op: "shell", command, cwd: shellCwd || undefined});
      if (result.cwd) shellCwd = result.cwd;
      if (result.stdout) terminalLine(result.stdout);
      if (result.stderr) terminalLine(result.stderr, "term-error");
      terminalLine(result.timed_out ? "命令超时，进程已终止" : result.code === null ? "进程被信号终止" : "退出码 " + result.code, "term-meta");
    } catch (error) {
      terminalLine(error.message, "term-error");
    } finally {
      shellInput.disabled = $("term-preset").disabled = false;
      shellInput.focus();
    }
  };
  shellInput.addEventListener("keydown", async event => {
    if (event.key !== "Tab" || event.altKey || event.ctrlKey || event.metaKey) return;
    if (!key || form.hidden || shellInput.disabled) return;
    event.preventDefault();
    const value = shellInput.value;
    const caret = shellInput.selectionStart ?? value.length;
    const line = value.slice(0, caret);
    try {
      const result = await call(key, {op: "complete", line, cwd: shellCwd || undefined});
      const matches = result.matches || [];
      if (!matches.length) return;
      const token = result.token || "";
      let replacement = matches[0];
      if (matches.length > 1) {
        for (const match of matches) {
          while (replacement && !match.startsWith(replacement)) replacement = replacement.slice(0, -1);
          if (!replacement) break;
        }
      }
      if (!replacement) {
        terminalLine("补全: " + matches.slice(0, 40).join("  "), "term-meta");
        return;
      }
      if (matches.length === 1 && !replacement.endsWith("/")) replacement += " ";
      const before = line.slice(0, line.length - token.length);
      const after = value.slice(caret);
      shellInput.value = before + replacement + after;
      const position = before.length + replacement.length;
      shellInput.setSelectionRange(position, position);
      if (matches.length > 1) terminalLine("补全: " + matches.slice(0, 40).join("  "), "term-meta");
    } catch { /* Completion is best-effort. */ }
  });
  const accountMenu = $("account-menu");
  const avatar = $("avatar-trigger");
  const dropdown = $("account-dropdown");
  function showAccountMenu(open) {
    dropdown.hidden = !open;
    avatar.setAttribute("aria-expanded", String(open));
  }
  accountMenu.onpointerenter = event => {
    if (event.pointerType === "mouse") showAccountMenu(true);
  };
  accountMenu.onpointerleave = event => {
    if (event.pointerType === "mouse" && !dropdown.contains(document.activeElement)) showAccountMenu(false);
  };
  avatar.onclick = event => showAccountMenu(event.pointerType === "mouse" || dropdown.hidden);
  accountMenu.onfocusout = event => {
    if (!accountMenu.contains(event.relatedTarget)) showAccountMenu(false);
  };
  accountMenu.onkeydown = event => {
    if (event.key === "Escape") { showAccountMenu(false); avatar.focus(); }
  };
  document.addEventListener("pointerdown", event => {
    if (!accountMenu.contains(event.target)) showAccountMenu(false);
  });
  $("disconnect").onclick=()=>{try{socket?.close();}catch{}rememberSession(null);sessionStorage.removeItem(sessionSecrets);key=null;location.reload();};
  $("up").onclick = () => run(() => list(current.slice(0,-1)));
  $("refresh").onclick = () => run(() => list(current));
  async function uploadFile(file,parts,expectedId,keepRecord=true){
    if(file.size>10*1024**3) throw Error("文件超过 10 GiB");
    const chunk=4*1024**2, hashes=[];
    for(let pos=0;pos<file.size;pos+=chunk) {
      progress("校验",file.name,pos,file.size);
      hashes.push(await digest(await file.slice(pos,pos+chunk).arrayBuffer()));
    }
    const id=await digest(encoder.encode(hashes.join("")));
    if(expectedId && expectedId!==id) throw Error("文件内容与原任务不同");
    const path=parts.join("/");
    const direct=await openTransfer({direction:"upload",path,id,total:file.size});
    let {offset}=await (await direct(0,null,true)).json();
    const rid=expectedId ? ([...history.values()].find(r=>r.id===id && r.path===path && r.state!=="已完成")?.rid || crypto.randomUUID()) : crypto.randomUUID();
    const save=async state=>{
      progress("上传",file.name,offset,file.size);
      if(keepRecord) await journal({rid,direction:"上传",path,name:file.name,offset,total:file.size,state,id});
    };
    runningUploads.add(rid);
    try{
      await save("传输中");
      do{
        const response=await direct(offset,file.slice(offset,offset+chunk));
        ({offset}=await response.json());
        await save(offset===file.size?"已完成":"传输中");
      }while(offset<file.size);
    }catch(e){await save("待续传");throw e;}finally{runningUploads.delete(rid);}
  }
  async function walk(entries,base){
    for await(const entry of entries){
      const parts=[...base,entry.name];
      if(entry.kind==="file") await uploadFile(await entry.getFile(),parts);
      else {await call(key,{op:"mkdir",path:parts.join("/")});await walk(entry.values(),parts);}
    }
  }
  $("folder").onclick=()=>run(async()=>{
    if(!window.showDirectoryPicker) throw Error("请使用支持目录选择器的桌面浏览器上传文件夹");
    const selected=await showDirectoryPicker();
    await walk([selected],relative(current));await list(current);
  });
  $("upload").onchange=()=>run(async()=>{
    const files=Array.from($("upload").files);$("upload").value="";
    for(const file of files) await uploadFile(file,[...relative(current),file.name]);
    await list(current);
  });
  const panel=$("file-panel");
  const isFileDrag=e=>Array.from(e.dataTransfer.types).includes("Files");
  panel.ondragover=e=>{
    if(!isFileDrag(e)) return;
    e.preventDefault();
    const allowed=!busy && relative(current)!==null;
    e.dataTransfer.dropEffect=allowed?"copy":"none";
    panel.classList.toggle("dropping",allowed);
  };
  panel.ondragleave=e=>{if(!panel.contains(e.relatedTarget)) panel.classList.remove("dropping");};
  window.addEventListener("dragend",()=>panel.classList.remove("dropping"));
  panel.ondrop=e=>{
    e.preventDefault();panel.classList.remove("dropping");
    if(!isFileDrag(e)) return;
    const items=Array.from(e.dataTransfer.items).filter(i=>i.kind==="file");
    const handles=items.map(i=>i.getAsFileSystemHandle?.());
    const files=Array.from(e.dataTransfer.files);
    run(async()=>{
      const base=relative(current);
      if(base===null) throw Error("当前目录不支持上传");
      if(handles.length && handles.every(Boolean)) await walk(await Promise.all(handles),base);
      else for(const file of files) await uploadFile(file,[...base,file.name]);
      await list(current);
    });
  };
  const playgroundPath = path => [...(workspace||"").split("/").filter(Boolean),...path.split("/").filter(Boolean)].join("/");
  playground = initPlayground({getKey:()=>key, call, encode, decode, files:{
    attachmentPath:path=>({
      absolute:homeLabel.replace(/\/$/,"")+"/"+playgroundPath(path),
      relative:playgroundPath(path)
    }),
    preview:(path,name)=>previewFile(playgroundPath(path),name),
    download:async(path,name,isDirectory)=>{
      if(busy) throw Error("当前有文件操作正在进行");
      busy=true;
      try { return await withDownload(signal=>(isDirectory?downloadFolder:downloadFile)(playgroundPath(path),name,undefined,signal)); }
      finally { busy=false; $("transfer").hidden=true; $("download-popup").hidden=true; }
    },
    edit:path=>editTextFile(playgroundPath(path)),
    remove:(path,recursive)=>call(key,{op:"delete",path:playgroundPath(path),recursive}),
    mkdir:path=>call(key,{op:"mkdir",path:playgroundPath(path)}),
    uploadBatch:async(selected,destination)=>{
      if(busy) throw Error("当前有文件操作正在进行");
      busy=true;
      const errors=[];
      try {
        for(const file of selected){
          const path=[destination,file.name].filter(Boolean).join("/");
          try { await uploadFile(file,playgroundPath(path).split("/")); }
          catch(error){ errors.push(file.name+"："+error.message); }
        }
        if(errors.length) throw Error(errors.join("；"));
      } finally {
        busy=false;
        $("transfer").hidden=true;
      }
    },
  }});
  const profileStore="xingxun.hosts.v1", sessionSecrets="xingxun.host-keys.v1";
  const hostDialog=$("host-dialog"), hostForm=$("host-form");
  let editingHost=null;
  function profiles(){return JSON.parse(localStorage.getItem(profileStore)||"[]");}
  function tabKeys(){return JSON.parse(sessionStorage.getItem(sessionSecrets)||"{}");}
  function hostOrigin(raw){
    const input=raw.trim();
    const local=/^(localhost|127(?:\.\d+){3}|\[::1\])(:\d+)?\/?$/i.test(input);
    const url=new URL(input.includes("://")?input:(local?"http://":"https://")+input);
    if(!["http:","https:"].includes(url.protocol)||url.username||url.password||url.pathname!=="/"||url.search||url.hash)
      throw Error("请填写管理入口的 IP 或地址，可包含端口。");
    if(url.protocol==="http:"&&!/^(localhost|127(?:\.\d+){3}|\[::1\])$/i.test(url.hostname))
      throw Error("远程管理入口需要 HTTPS，也可以填写本机 SSH 隧道的地址。");
    return url.origin;
  }
  function editHost(profile){
    editingHost=profile?.origin||null;
    $("host-name").value=profile?.name||"";
    $("host-address").value=profile?.origin||"";
    $("host-key").value=profile?(tabKeys()[profile.origin]||profile.secret||""):"";
    $("host-remember").checked=Boolean(profile?.secret);
    $("host-save").textContent=profile?"保存修改":"保存主机";
  }
  const launches=new Map();
  function connectHost(profile){
    const secret=tabKeys()[profile.origin]||profile.secret;
    if(!secret){editHost(profile);$("host-key").focus();$("host-note").textContent="请输入此主机的密钥并保存。";return;}
    const token=crypto.randomUUID();
    const popup=window.open(profile.origin+"/#connect-host="+token,"_blank");
    if(!popup){$("host-note").textContent="请允许本页面打开主机标签页。";return;}
    launches.set(token,{popup,origin:profile.origin,secret});
    setTimeout(()=>{
      if(launches.delete(token))$("host-note").textContent="连接超时。请检查管理入口、隧道和目标主机的客户端版本。";
    },30000);
  }
  function renderHosts(){
    const list=$("host-list");list.replaceChildren();
    for(const profile of profiles()){
      const row=document.createElement("div");row.className="host-row";
      const name=document.createElement("strong");name.textContent=profile.name||profile.origin;
      if(profile.name){const address=document.createElement("small");address.textContent=profile.origin;name.append(address);}
      row.append(name);
      for(const [label,action] of [["连接",()=>connectHost(profile)],["编辑",()=>editHost(profile)],["删除",()=>{
        if(!confirm("删除主机配置 "+profile.origin+"？"))return;
        localStorage.setItem(profileStore,JSON.stringify(profiles().filter(p=>p.origin!==profile.origin)));
        const keys=tabKeys();delete keys[profile.origin];sessionStorage.setItem(sessionSecrets,JSON.stringify(keys));
        if(editingHost===profile.origin)editHost(null);
        renderHosts();
      }]]){
        const button=document.createElement("button");button.textContent=label;button.onclick=action;row.append(button);
      }
      list.append(row);
    }
  }
  function showHosts(){
    editHost(null);renderHosts();$("host-note").textContent="";hostDialog.showModal();
  }
  $("manage-hosts").textContent=location.host;
  $("manage-hosts").title="主机管理";
  $("manage-hosts").setAttribute("aria-label","主机管理 · "+location.host);
  $("login-hosts").onclick=$("manage-hosts").onclick=showHosts;
  $("host-close").onclick=()=>hostDialog.close();
  hostDialog.addEventListener("close",()=>editHost(null));
  hostForm.onsubmit=e=>{
    e.preventDefault();
    try{
      const origin=hostOrigin($("host-address").value),secret=$("host-key").value;
      const all=profiles(),keys=tabKeys();
      if(origin!==editingHost&&all.some(p=>p.origin===origin))throw Error("该管理地址已存在，请点击编辑。");
      const profile={origin,name:$("host-name").value.trim()};
      if($("host-remember").checked)profile.secret=secret;
      if(editingHost)delete keys[editingHost];
      keys[origin]=secret;
      sessionStorage.setItem(sessionSecrets,JSON.stringify(keys));
      localStorage.setItem(profileStore,JSON.stringify([...all.filter(p=>p.origin!==editingHost),profile]));
      editHost(null);renderHosts();$("host-note").textContent="已保存。点击连接可打开该主机。";
    }catch(error){$("host-note").textContent=error.message;}
  };
  // Release a credential only to the selected window at its exact configured origin.
  const launchToken=location.hash.match(/^#connect-host=([a-f0-9-]{36})$/)?.[1];
  const launcher=launchToken?window.opener:null;
  window.addEventListener("message",event=>{
    const msg=event.data;
    if(!msg||typeof msg!=="object")return;
    if(msg.type==="host-ready"){
      const pending=launches.get(msg.token);
      if(!pending||event.source!==pending.popup||event.origin!==pending.origin)return;
      launches.delete(msg.token);
      event.source.postMessage({type:"host-login",token:msg.token,secret:pending.secret},pending.origin);
    }else if(msg.type==="host-login"&&launcher&&event.source===launcher&&msg.token===launchToken&&location.hash.startsWith("#connect-host=")){
      window.history.replaceState(null,"","#server");window.opener=null;
      // A same-origin popup inherits a snapshot of sessionStorage from its opener.
      rememberSession(null);
      login(msg.secret);
    }
  });
  let saved;
  try { saved=sessionStorage.getItem(sessionKey); } catch {}
  if(launcher)launcher.postMessage({type:"host-ready",token:launchToken},"*");
  else if(saved) login(saved);

}
