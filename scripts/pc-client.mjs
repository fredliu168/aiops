import http from "node:http";
import https from "node:https";
import {readFile} from "node:fs/promises";
import {randomUUID} from "node:crypto";
import {spawn} from "node:child_process";
import tls from "node:tls";
import {fileURLToPath} from "node:url";
import {dirname,resolve,sep} from "node:path";

const root=resolve(dirname(fileURLToPath(import.meta.url)),"..");
const webRoot=resolve(root,"web"),managerPath=resolve(root,"pc-client/index.html");
const host="127.0.0.1",port=4178,authority=host+":"+port,base="http://"+authority;
const targets=new Map();
const systemCAs=tls.getCACertificates("default");
const staticFiles=new Map([
  ["/app.js",["app.js","text/javascript"]],
  ["/playground.js",["playground.js","text/javascript"]],
  ["/xingxun.svg",["xingxun.svg","image/svg+xml"]],
  ["/vendor/xterm.js",["vendor/xterm.js","text/javascript"]],
  ["/vendor/addon-fit.js",["vendor/addon-fit.js","text/javascript"]],
  ["/vendor/xterm.css",["vendor/xterm.css","text/css"]],
  ["/vendor/marked.umd.js",["vendor/marked.umd.js","text/javascript"]],
  ["/vendor/purify.min.js",["vendor/purify.min.js","text/javascript"]],
]);
const mime=type=>type+"; charset=utf-8";
const headers={
  "Cache-Control":"no-store",
  "X-Content-Type-Options":"nosniff",
  "Referrer-Policy":"no-referrer",
  "Content-Security-Policy":`default-src 'self'; img-src 'self' data:; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws://${authority}; object-src 'none'; frame-ancestors 'none'; base-uri 'none'`,
};

function localRequest(req){
  if(req.headers.host!==authority)return false;
  const origin=req.headers.origin;
  return !origin||origin===base;
}
function parseTarget(value){
  let url;
  try{url=new URL(value)}catch{throw Error("服务器地址无效")}
  if(url.username||url.password||url.pathname!=="/"||url.search||url.hash)throw Error("请只填写服务器协议、IP / 域名和端口")
  if(url.protocol==="https:")return url;
  if(url.protocol==="http:"&&/^(localhost|127(?:\.\d+){3}|\[::1\])$/i.test(url.hostname))return url;
  throw Error("远程管理请使用 HTTPS；HTTP 仅允许用于本机 SSH 隧道")
}
function parseCa(value=""){
  if(!value)return "";
  if(typeof value!=="string"||value.length>256*1024||!/^\s*-----BEGIN CERTIFICATE-----[\s\S]+-----END CERTIFICATE-----\s*$/.test(value))throw Error("CA 证书文件无效；请选择 PEM / CRT 格式证书");
  return value;
}
function tlsOptions(ca){return ca?{ca:[...systemCAs,ca]}:{}}
function send(res,status,body,contentType="text/plain; charset=utf-8"){
  res.writeHead(status,{...headers,"Content-Type":contentType});res.end(body);
}
function proxyError(error){
  const code=error.code||"UPSTREAM_ERROR";
  const certificate=["CERT_HAS_EXPIRED","DEPTH_ZERO_SELF_SIGNED_CERT","ERR_TLS_CERT_ALTNAME_INVALID","SELF_SIGNED_CERT_IN_CHAIN","UNABLE_TO_VERIFY_LEAF_SIGNATURE"].includes(code);
  const message=certificate?`HTTPS 证书校验失败（${code}）：${error.message}`:`目标服务连接失败（${code}）：${error.message}`;
  console.error(`[pc-client] ${message}`);
  return JSON.stringify({code,message});
}
async function readBody(req,limit=8192){
  const chunks=[];let size=0;
  for await(const chunk of req){size+=chunk.length;if(size>limit)throw Error("请求内容过大");chunks.push(chunk)}
  return Buffer.concat(chunks).toString("utf8");
}
function upstreamFor(id,tail,search=""){
  const target=targets.get(id);if(!target)return null;
  const url=new URL(target.origin);url.pathname="/"+tail.replace(/^\/+/,"");url.search=search;return {url,ca:target.ca};
}
function proxy(req,res,target){
  const {url,ca}=target;
  const client=url.protocol==="https:"?https:http;
  const allowedHeaders=["content-type","content-length","authorization","x-offset","x-probe"];
  const requestHeaders={host:url.host};
  for(const name of allowedHeaders)if(req.headers[name])requestHeaders[name]=req.headers[name];
  const streaming=url.pathname==="/v1/playground";
  const outgoing=client.request(url,{...(url.protocol==="https:"?tlsOptions(ca):{}),method:req.method,headers:requestHeaders,timeout:streaming?30*60*1000:60000},reply=>{
    const responseHeaders={"Content-Type":reply.headers["content-type"]||"application/octet-stream"};
    for(const name of ["content-length","cache-control","x-total","x-version","x-offset","accept-ranges","content-range"]){if(reply.headers[name])responseHeaders[name]=reply.headers[name]}
    if(streaming){responseHeaders["Cache-Control"]="no-store";responseHeaders["X-Accel-Buffering"]="no"}
    res.writeHead(reply.statusCode||502,responseHeaders);if(streaming)res.flushHeaders();reply.on("error",()=>res.destroy());reply.pipe(res);
  });
  outgoing.on("timeout",()=>outgoing.destroy(Error("目标服务请求超时")));
  outgoing.on("error",error=>{if(!res.headersSent)send(res,502,proxyError(error),mime("application/json"));else res.destroy()});
  res.on("close",()=>outgoing.destroy());
  let size=0;req.on("data",chunk=>{size+=chunk.length;if(size>8*1024*1024){outgoing.destroy();res.destroy()}});
  req.on("aborted",()=>outgoing.destroy());req.pipe(outgoing);
}

const server=http.createServer(async(req,res)=>{
  res.writeHead= res.writeHead.bind(res);
  if(!localRequest(req)){res.writeHead(403,headers);return res.end()}
  let url;
  try{url=new URL(req.url,base)}catch{send(res,400,"请求地址无效");return}
  if(req.method==="GET"&&url.pathname==="/"){
    try{send(res,200,await readFile(managerPath),mime("text/html"))}catch{send(res,500,"本地客户端页面读取失败")};return;
  }
  if(req.method==="POST"&&url.pathname==="/api/targets"){
    try{const data=JSON.parse(await readBody(req,300*1024));const target=parseTarget(data.origin),ca=parseCa(data.caPem);if(targets.size>500)targets.clear();const id=randomUUID();targets.set(id,{origin:target.origin,ca});send(res,201,JSON.stringify({id}),mime("application/json"))}catch(error){send(res,400,error.message)}return;
  }
  if(req.method==="POST"&&url.pathname==="/api/probe"){
    try{const data=JSON.parse(await readBody(req,300*1024));const target=parseTarget(data.origin),ca=parseCa(data.caPem);const probeUrl=new URL("/health",target);const client=target.protocol==="https:"?https:http;const result=await new Promise(resolve=>{const call=client.get(probeUrl,{...tlsOptions(ca),timeout:3000},reply=>{reply.resume();resolve({online:reply.statusCode===200,error:reply.statusCode===200?"":`服务器返回 HTTP ${reply.statusCode}`})});call.on("timeout",()=>{call.destroy();resolve({online:false,error:"连接超时",code:"ETIMEDOUT"})});call.on("error",error=>resolve({online:false,error:error.message,code:error.code||"UPSTREAM_ERROR"}))});send(res,200,JSON.stringify(result),mime("application/json"))}catch(error){send(res,400,error.message)}return;
  }
  const route=url.pathname.match(/^\/r\/([0-9a-f-]{36})\/(.*)$/i);
  if(route&&req.method==="GET"&&route[2]===""){
    if(!targets.has(route[1])){send(res,404,"连接已过期，请返回客户端重新连接");return}
    try{let page=await readFile(resolve(webRoot,"index.html"),"utf8");const rootPath="/r/"+route[1];const target=targets.get(route[1]);const label=new URL(target.origin).host;const runtime=`<script>window.XINGXUN_PC_CLIENT=true;window.XINGXUN_PC_API_ROOT=${JSON.stringify(rootPath)};window.XINGXUN_PC_TARGET_LABEL=${JSON.stringify(label)};</script>`;page=page.replace("<title>",runtime+"<title>").replace("远程服务器管理","本地客户端 · "+label);send(res,200,page,mime("text/html"))}catch{send(res,500,"管理界面加载失败")};return;
  }
  if(req.method==="GET"&&staticFiles.has(url.pathname)){
    const [file,type]=staticFiles.get(url.pathname);try{send(res,200,await readFile(resolve(webRoot,file)),mime(type))}catch{send(res,404,"资源不存在")};return;
  }
  if(req.method==="GET"&&url.pathname.startsWith("/file-viewer/")){
    try{const name=decodeURIComponent(url.pathname.slice("/file-viewer/".length));if(!name||name.split("/").some(part=>!part||part==="."||part===".."))throw Error();const file=resolve(root,"file-viewer",name);if(!file.startsWith(resolve(root,"file-viewer")+sep))throw Error();const ext=file.split(".").at(-1);const type=({js:"text/javascript",mjs:"text/javascript",css:"text/css",wasm:"application/wasm",json:"application/json",svg:"image/svg+xml",png:"image/png",woff2:"font/woff2"})[ext]||"application/octet-stream";res.writeHead(200,{...headers,"Content-Type":type});res.end(await readFile(file))}catch{send(res,404,"预览组件未安装")};return;
  }
  const api=url.pathname.match(/^\/r\/([0-9a-f-]{36})\/(.+)$/i);
  if(api){
    const tail=api[2];
    const allowed=new Set(["v1/challenge","v1/call","v1/data","v1/playground","history/v1/challenge","history/v1/call"]);
    if(req.method!=="POST"||!allowed.has(tail)){send(res,404,"路由不存在");return}
    const target=upstreamFor(api[1],tail,url.search);if(!target){send(res,404,"连接已过期，请返回客户端重新连接");return}
    proxy(req,res,target);return;
  }
  send(res,404,"路由不存在");
});

server.on("upgrade",(req,socket,head)=>{
  socket.on("error",()=>{});let url;try{url=new URL(req.url,base)}catch{return socket.destroy()}
  if(!localRequest(req))return socket.destroy();
  const match=url.pathname.match(/^\/r\/([0-9a-f-]{36})\/(v1\/(?:term|browser))$/i);if(!match)return socket.destroy();
  const target=upstreamFor(match[1],match[2],url.search);if(!target)return socket.destroy();
  const client=target.url.protocol==="https:"?https:http;
  const forwarded={...req.headers,host:target.url.host};delete forwarded.origin;delete forwarded.referer;
  const outgoing=client.request(target.url,{...(target.url.protocol==="https:"?tlsOptions(target.ca):{}),method:"GET",headers:forwarded});outgoing.end();
  outgoing.on("upgrade",(reply,remote,remoteHead)=>{
    let raw=`HTTP/1.1 101 ${reply.statusMessage}\r\n`;for(let i=0;i<reply.rawHeaders.length;i+=2)raw+=`${reply.rawHeaders[i]}: ${reply.rawHeaders[i+1]}\r\n`;socket.write(raw+"\r\n");
    if(remoteHead.length)socket.write(remoteHead);if(head.length)remote.write(head);
    socket.on("error",()=>remote.destroy());socket.on("close",()=>remote.destroy());remote.on("error",()=>socket.destroy());remote.on("close",()=>socket.destroy());remote.pipe(socket);socket.pipe(remote);
  });
  outgoing.on("response",reply=>{socket.end(`HTTP/1.1 ${reply.statusCode} ${reply.statusMessage}\r\n\r\n`);reply.resume()});outgoing.on("error",()=>socket.destroy());socket.on("close",()=>outgoing.destroy());
});

function openBrowser(){
  let command,args;
  if(process.platform==="darwin"){command="open";args=[base]}
  else if(process.platform==="win32"){command="cmd";args=["/c","start","",base]}
  else{command="xdg-open";args=[base]}
  try{const child=spawn(command,args,{stdio:"ignore",detached:true});child.unref()}catch{}
}
server.listen(port,host,()=>{console.log(`星巡本地客户端：http://${authority}`);openBrowser()});
for(const signal of ["SIGINT","SIGTERM"])process.on(signal,()=>server.close(()=>process.exit(0)));
