const $=id=>document.getElementById(id);
let hosts=[];
const launches=new Map();
window.addEventListener("message",event=>{
  const message=event.data;
  if(!message||message.type!=="host-ready")return;
  const pending=launches.get(message.token);
  if(!pending||event.source!==pending.popup||event.origin!==pending.origin)return;
  launches.delete(message.token);
  event.source.postMessage({type:"host-login",token:message.token,secret:pending.secret},pending.origin);
});
async function api(url,options={}){
  const response=await fetch(url,{credentials:"same-origin",cache:"no-store",...options});
  if(!response.ok)throw Error(await response.text()||`请求失败 (${response.status})`);
  return response.status===204?null:response.json();
}
$("auth-form").onsubmit=async event=>{
  event.preventDefault();const submit=$("auth-submit");submit.disabled=true;
  try{
    const body=new URLSearchParams(new FormData(event.currentTarget));
    await api("/api/account/login",{method:"POST",headers:{"Content-Type":"application/x-www-form-urlencoded"},body});
    await load();
  }catch(error){$("auth-note").textContent=error.message}finally{submit.disabled=false}
};
function renderHosts(){
  const grid=$("servers");grid.replaceChildren();
  if(!hosts.length){const empty=document.createElement("div");empty.className="empty";empty.textContent="还没有服务器，点击“添加服务器”开始配置。";grid.append(empty);return}
  for(const host of hosts){
    const card=document.createElement("article");card.className="card";
    const open=()=>{const token=crypto.randomUUID();const popup=window.open(host.origin+"/#connect-host="+token,"_blank");if(popup)launches.set(token,{popup,origin:host.origin,secret:host.secret});else $("list-note").textContent="请允许浏览器打开新标签页，然后重试。"};
    const top=document.createElement("button");top.type="button";top.className="card-top";top.style.cssText="width:100%;padding:0;border:0;background:transparent;text-align:left;cursor:pointer";top.onclick=open;
    const icon=document.createElement("span");icon.className="server-icon";icon.setAttribute("aria-hidden","true");icon.innerHTML='<svg viewBox="0 0 24 24"><rect x="3" y="3" width="18" height="8" rx="2"/><rect x="3" y="13" width="18" height="8" rx="2"/><path d="M7 7h.01M7 17h.01M11 7h6M11 17h6"/></svg>';
    const info=document.createElement("span");info.className="server-info";
    const name=document.createElement("strong");name.textContent=host.name||host.origin;
    const address=document.createElement("small");address.textContent=host.origin;info.append(name,address);top.append(icon,info);
    const state=document.createElement("div");state.className="configured";state.textContent="已配置";
    const actions=document.createElement("div");actions.className="card-actions";
    const connect=document.createElement("button");connect.type="button";connect.className="connect";connect.textContent="连接";connect.onclick=open;
    const edit=document.createElement("button");edit.type="button";edit.textContent="编辑";edit.onclick=()=>editHost(host);
    const remove=document.createElement("button");remove.type="button";remove.className="delete";remove.textContent="删除";
    remove.onclick=async()=>{if(!confirm(`删除服务器配置“${host.name||host.origin}”？`))return;try{await api("/api/account/hosts",{method:"DELETE",headers:{"Content-Type":"application/json"},body:JSON.stringify({origin:host.origin})});await load()}catch(error){$("list-note").textContent=error.message}};
    actions.append(connect,edit,remove);card.append(top,state,actions);grid.append(card);
  }
}
async function load(){
  const session=await api("/api/account/session");$("who").textContent=session.username;$("role-label").textContent=session.role==="admin"?"系统管理员":"用户";$("avatar").textContent=session.username.slice(0,1).toUpperCase();
  $("auth").classList.add("hidden");$("dashboard").classList.remove("hidden");
  hosts=(await api("/api/account/hosts")).hosts;renderHosts();
  if(session.role==="admin"){$("admin-panel").classList.remove("hidden");await loadAdmin()}
}
function editHost(host){
  const form=$("host-form");form.elements.name.value=host?.name||"";form.elements.address.value="";form.elements.port.value="8010";
  if(host){const url=new URL(host.origin);form.elements.address.value=url.hostname;form.elements.port.value=url.port||(url.protocol==="https:"?"443":"80");}
  form.elements.secret.value=host?.secret||"";form.dataset.original=host?.origin||"";
  $("host-title").textContent=host?"编辑服务器":"添加服务器";$("host-note").textContent="";$("host-modal").showModal();
}
$("add").onclick=()=>editHost(null);$("close-modal").onclick=()=>$("host-modal").close();
$("host-form").onsubmit=async event=>{
  event.preventDefault();const form=event.currentTarget;
  try{
    const address=form.elements.address.value.trim(),port=Number(form.elements.port.value);
    if(!Number.isInteger(port)||port<1||port>65535)throw Error("服务端口需为 1 到 65535 之间的整数。");
    if(address.includes("://")||/[/?#@\s]/.test(address))throw Error("请填写纯 IP 或域名，端口请单独填写。");
    const local=/^(localhost|127(?:\.\d+){3}|\[::1\])$/i.test(address);
    let raw=(local?"http://":"https://")+address+":"+port;
    const url=new URL(raw);
    if(!["http:","https:"].includes(url.protocol)||url.username||url.password||url.pathname!=="/"||url.search||url.hash||url.protocol==="http:"&&!/^(localhost|127(?:\.\d+){3}|\[::1\])$/i.test(url.hostname))throw Error("请填写有效管理地址；远程服务器需使用 HTTPS。");
    await api("/api/account/hosts",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({name:form.elements.name.value.trim(),origin:url.origin,secret:form.elements.secret.value,previous_origin:form.dataset.original||null})});
    $("host-modal").close();await load();
  }catch(error){$("host-note").textContent=error.message}
};
$("logout").onclick=async()=>{await fetch("/api/account/logout",{method:"POST",credentials:"same-origin"});location.reload()};
$("create-user").onsubmit=async event=>{
  event.preventDefault();const form=event.currentTarget;
  try{const body=new URLSearchParams(new FormData(form));const result=await fetch("/api/admin/users",{method:"POST",credentials:"same-origin",headers:{"Content-Type":"application/x-www-form-urlencoded"},body});if(!result.ok)throw Error(await result.text());$("admin-note").textContent="用户已创建。请将初始密码安全地交给该用户。";form.reset();await loadAdmin()}catch(error){$("admin-note").textContent=error.message}
};
async function loadAdmin(){
  try{
    const users=(await api("/api/admin/users")).users;const list=$("user-list");list.replaceChildren();
    for(const user of users){const row=document.createElement("span");row.className="user-chip";row.textContent=`${user.username} · ${user.role==="admin"?"系统管理员":"普通用户"}`;list.append(row)}
    const events=(await api("/api/admin/audit")).events;const body=$("audit-list");body.replaceChildren();
    for(const event of events){const row=document.createElement("tr");for(const value of [new Date(event.created*1000).toLocaleString(),event.username,event.action,event.origin]){const cell=document.createElement("td");cell.textContent=value;cell.style.padding="9px 7px";cell.style.borderBottom="1px solid #e8edf5";row.append(cell)}body.append(row)}
    if(!events.length){const row=document.createElement("tr"),cell=document.createElement("td");cell.colSpan=4;cell.textContent="暂无操作记录";row.append(cell);body.append(row)}
  }catch(error){$("admin-note").textContent=error.message}
}
load().catch(error=>{if(!error.message.includes("401"))$("auth-note").textContent=error.message});
