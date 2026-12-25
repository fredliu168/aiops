import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {createHash,randomBytes} from "node:crypto";
import {mkdtemp,mkdir,open,readdir,realpath,writeFile,truncate,rm,symlink} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {once} from "node:events";
import {createServer} from "node:net";
import {call,importSecret} from "../web/app.js";

const probe = createServer().listen(0,"127.0.0.1");
await once(probe,"listening");
const port = probe.address().port;
await new Promise(resolve => probe.close(resolve));
const base = "http://127.0.0.1:" + port;
const dir = await mkdtemp(join(tmpdir(),"xingxun-aiops-"));
const secret = randomBytes(32).toString("hex");
let child;
try {
  await mkdir(join(dir,"data"));
  await mkdir(join(dir,"terminal","Documents"),{recursive:true});
  const terminalHome = await realpath(join(dir,"terminal"));
  const browseHome = await realpath(join(dir,"data"));
  await writeFile(join(dir,"key"),secret,{mode:0o600});
  await symlink(join(dir,"key"),join(dir,"data/outside"));
  child = spawn("target/debug/xingxun-aiops",[],{env:{
    ...process.env,LISTEN:"127.0.0.1:"+port,KEY_FILE:join(dir,"key"),
    FILE_ROOT:browseHome,BROWSE_HOME:browseHome,TERMINAL_HOME:terminalHome,
  }});
  const fetchReal = globalThis.fetch;
  let ready = false;
  for(let i=0;i<100;i++) {
    try {ready = (await fetch(base + "/health")).ok;} catch {}
    if(ready) break;
    await new Promise(r=>setTimeout(r,30));
  }
  assert.ok(ready);
  assert.equal((await fetch(base)).status,404);
  const key = await importSecret(secret);
  assert.equal((await call(key,{op:"home",path:"."},base)).home_label,browseHome);
  assert.equal((await call(key,{op:"shell",command:"pwd"},base)).stdout.trim(),terminalHome);
  for (const command of ["date", "uname", "whoami"]) {
    const result = await call(key, {op:"shell", command}, base);
    assert.equal(result.code, 0);
    assert.ok(result.stdout.trim());
    assert.equal(result.stderr, "");
  }
  const combined = await call(key, {op:"shell", command:"date; uname"}, base);
  assert.equal(combined.code, 0);
  assert.ok(combined.stdout.trim());
  const arbitrary = await call(key, {op:"shell", command:"printf 'hello-%s' 42"}, base);
  assert.equal(arbitrary.stdout, "hello-42");
  assert.equal(arbitrary.stderr, "");
  const changed = await call(key, {op:"shell", command:"cd /tmp"}, base);
  assert.ok(changed.cwd);
  const pwd = await call(key, {op:"shell", command:"pwd", cwd: changed.cwd}, base);
  assert.match(pwd.stdout.trim(), /(^|\/)tmp$/);
  const home = await call(key,{op:"shell",command:"cd ~ && pwd",cwd:changed.cwd},base);
  assert.equal(home.stdout.trim(),terminalHome);
  const tilde = await call(key,{op:"complete",line:"cd ~/Doc",cwd:changed.cwd},base);
  assert.deepEqual(tilde.matches,["~/Documents/"]);
  await assert.rejects(call(key, {op:"shell", command:"pwd", cwd:"relative/path"}, base), /绝对路径/);
  await assert.rejects(call(key, {op:"shell", command:"vim /tmp/not-opened.txt"}, base), /连接终端/);
  const paths = await call(key, {op:"complete", line:"cd /tm"}, base);
  assert.ok(paths.matches.includes("/tmp/"), JSON.stringify(paths.matches));
  const commands = await call(key, {op:"complete", line:"ech"}, base);
  assert.ok(commands.matches.includes("echo"), JSON.stringify(commands.matches));
  const listing = await call(key, {op:"complete", line:"", cwd:"/tmp"}, base);
  assert.ok(Array.isArray(listing.matches));
  const partial = await call(key, {op:"complete", line:"cd Doc"}, base);
  assert.ok(partial.matches.includes("Documents/"), JSON.stringify(partial.matches));
  const dirs = await call(key, {op:"complete", line:"cd "}, base);
  assert.ok(dirs.matches.length > 0);
  assert.ok(dirs.matches.every(name => name.endsWith("/")), JSON.stringify(dirs.matches.slice(0, 8)));
  assert.ok(dirs.matches.every(name => !name.startsWith(".")), JSON.stringify(dirs.matches.slice(0, 8)));
  const files = await call(key, {op:"complete", line:"ls "}, base);
  assert.ok(files.matches.every(name => !name.startsWith(".")), JSON.stringify(files.matches.slice(0, 8)));

  // Interactive PTY session: derive the per-session keys, attach and run one command.
  const {session, salt} = await call(key, {op:"terminal"}, base);
  const hkdf = await importSecret(secret);
  const saltBytes = Uint8Array.from(salt.match(/../g), pair => parseInt(pair, 16));
  const derive = direction => crypto.subtle.deriveKey(
    {name:"HKDF", hash:"SHA-256", salt: saltBytes, info:new TextEncoder().encode("api-ssh/v1/term/" + direction)},
    hkdf, {name:"AES-GCM", length:256}, false, ["encrypt","decrypt"]);
  const c2s = await derive("c2s"), s2c = await derive("s2c");
  let sent = 0, receivedFrames = 0, output = "", failure = null;
  const seal = async plain => {
    const iv = new Uint8Array(12);
    new DataView(iv.buffer).setBigUint64(4, BigInt(sent++));
    const sealed = new Uint8Array(await crypto.subtle.encrypt({name:"AES-GCM", iv}, c2s, plain));
    const frame = new Uint8Array(12 + sealed.length);
    frame.set(iv); frame.set(sealed, 12);
    return frame;
  };
  const terminal = new WebSocket(`ws://127.0.0.1:${port}/v1/term?s=${session}`);
  terminal.binaryType = "arraybuffer";
  const opened = new Promise((resolve, reject) => {
    terminal.onopen = resolve;
    terminal.onerror = () => reject(Error("terminal websocket failed"));
  });
  let chain = Promise.resolve();
  terminal.onmessage = event => {
    chain = chain.then(async () => {
      const bytes = new Uint8Array(event.data);
      const expected = new Uint8Array(12);
      new DataView(expected.buffer).setBigUint64(4, BigInt(receivedFrames));
      assert.deepEqual(bytes.subarray(0, 12), expected);
      const plain = new Uint8Array(await crypto.subtle.decrypt({name:"AES-GCM", iv: bytes.subarray(0, 12)}, s2c, bytes.subarray(12)));
      receivedFrames++;
      if (plain[0] === 1) output += new TextDecoder().decode(plain.subarray(1));
    }).catch(error => { failure = failure || error; });
  };
  await opened;
  const hello = new Uint8Array(5);
  hello[0] = 0;
  new DataView(hello.buffer).setUint16(1, 80);
  new DataView(hello.buffer).setUint16(3, 24);
  terminal.send(await seal(hello));
  const checkHome = 'printf "PTY_HOME=%s|%s|%s\\n" "$PWD" "$HOME" ~\n';
  const expectedHome = "PTY_HOME=" + [terminalHome,terminalHome,terminalHome].join("|");
  terminal.send(await seal(new Uint8Array([1, ...new TextEncoder().encode(checkHome)])));
  for (let i = 0; i < 100 && !output.includes(expectedHome) && !failure; i++) await new Promise(r => setTimeout(r, 50));
  assert.ifError(failure);
  assert.ok(output.includes(expectedHome), "PTY must start in the configured shell home");
  terminal.close();
  const request = body => call(key,body,base);
  let captured, tamper = false;
  globalThis.fetch = async (url,init) => {
    if(url.endsWith("/v1/call")) captured = init;
    const res = await fetchReal(url,init);
    if(tamper && url.endsWith("/v1/call")) {
      const payload = await res.json();
      payload.data = (payload.data[0] === "A" ? "B" : "A") + payload.data.slice(1);
      return Response.json(payload);
    }
    return res;
  };
  const data = randomBytes(4*1024*1024).toString("base64");
  await request({op:"upload",path:"round-trip.bin",data});
  assert.ok(!captured.body.includes("round-trip.bin"));
  assert.equal((await fetchReal(base+"/v1/call",captured)).status,401);
  assert.equal((await request({op:"read",path:"round-trip.bin"})).data,data);
  await assert.rejects(request({op:"upload",path:"round-trip.bin",data:""}));
  assert.equal((await request({op:"read",path:"round-trip.bin"})).data,data);
  assert.ok((await request({op:"list",path:"."})).some(e=>e.name==="round-trip.bin"));
  await assert.rejects(request({op:"read",path:"../key"}));
  await assert.rejects(request({op:"read",path:"outside"}));
  await assert.rejects(call(await importSecret("00".repeat(32)),{op:"list",path:"."},base),/认证失败/);
  const args={op:"part",path:"resume.bin",id:"ab".repeat(32),total:4194305};
  await request({...args,offset:0,data});
  assert.equal((await request({...args,offset:0})).offset,4194304);
  await assert.rejects(request({...args,offset:0,data:"YQ=="}));
  await request({...args,offset:4194304,data:"YQ=="});
  assert.equal((await request({op:"range",path:args.path,offset:4194304})).data,"YQ==");
  await truncate(join(dir,"data",args.path),10*1024**3);
  assert.equal((await request({op:"range",path:args.path,offset:10*1024**3-1})).data,"AA==");

  // Resume beyond 10 GiB without transferring a multi-gigabyte test fixture.
  const offset = 10 * 1024**3 + 1;
  const file = {direction:"upload",path:"large.bin",id:args.id,total:offset+1};
  const {token} = await request({op:"transfer",file});
  const send = (position,body) => fetch(base+"/v1/data",{
    method:"POST",body,headers:{
      Authorization:"Bearer "+token,"X-Offset":String(position),
      ...(body == null ? {"X-Probe":"1"} : {}),
    },
  });
  assert.deepEqual(await (await send(0)).json(),{offset:0});
  const parts = (await readdir(browseHome)).filter(name=>name.startsWith(".api-part-"));
  assert.equal(parts.length,1);
  await truncate(join(browseHome,parts[0]),offset);
  assert.deepEqual(await (await send(0)).json(),{offset});
  assert.equal((await request({...args,path:file.path,total:file.total,offset:0})).offset,offset);
  const history = operation => call(key,operation,base+"/history");
  const record = {...file,direction:"上传",rid:"large",name:file.path,offset,state:"待续传"};
  await history({op:"save",record});
  assert.deepEqual(await history({op:"list"}),[record]);
  await assert.rejects(history({op:"save",record:{...record,offset:file.total+1}}),/无效传输记录/);
  await assert.rejects(history({op:"save",record:{...record,direction:"下载"}}),/无效传输记录/);
  assert.equal((await send(offset-1,"a")).status,409);
  assert.equal((await send(offset,"ab")).status,409);
  assert.deepEqual(await (await send(offset,"a")).json(),{offset:file.total});
  const large = await open(join(browseHome,file.path));
  try {
    assert.equal((await large.stat()).size,file.total);
    const tail = await large.read(Buffer.alloc(1),0,1,offset);
    assert.equal(tail.buffer.toString(),"a");
  } finally {
    await large.close();
  }
  await assert.rejects(request({op:"range",path:file.path,offset}),/文件大小或偏移超限/);
  await request({op:"mkdir",path:"docs"});
  const path="docs/note";
  await request({op:"upload",path,data:"YQ=="});
  const hash=text=>createHash("sha256").update(text).digest("hex");
  await request({op:"edit",path,original:hash("a"),text:"b"});
  await assert.rejects(request({op:"edit",path,original:hash("a"),text:"lost"}));
  await request({op:"edit",path,original:hash("b"),text:"c",append:true});
  assert.equal((await request({op:"read",path})).data,"YmM=");
  // 二进制覆盖保存（客户端保存编辑后的 xlsx 走这条）。
  await request({op:"save",path:"sheet.bin",original:"",data:"AAEC",create:true});
  assert.equal((await request({op:"read",path:"sheet.bin"})).data,"AAEC");
  const binHash = createHash("sha256").update(Buffer.from([0,1,2])).digest("hex");
  await assert.rejects(request({op:"save",path:"sheet.bin",original:hash("wrong"),data:"Aw=="}));
  assert.equal((await request({op:"read",path:"sheet.bin"})).data,"AAEC");
  await request({op:"save",path:"sheet.bin",original:binHash,data:"AwQF"});
  assert.equal((await request({op:"read",path:"sheet.bin"})).data,"AwQF");
  await assert.rejects(request({op:"save",path:"missing.bin",original:"",data:"AA=="}));
  await request({op:"delete",path:"sheet.bin",recursive:false});
  for(let i=0;i<101;i++) await writeFile(join(dir,"data/docs",String(i)),"");
  const first=await request({op:"page",path:"docs"});
  assert.equal(first.entries.length,100);
  const last=await request({op:"page",path:"docs",after:first.next});
  assert.equal(last.entries.length,2);
  assert.equal(last.entries.at(-1).bytes,2);
  await assert.rejects(request({op:"delete",path:".",recursive:true}));
  await assert.rejects(request({op:"delete",path:"docs",recursive:false}));
  await request({op:"delete",path,recursive:false});
  await request({op:"delete",path:"docs",recursive:true});
  tamper = true;
  await assert.rejects(request({op:"list",path:"."}));
  console.log("PASS: web assets, encrypted 4 MiB round trip, no overwrite, directory listing, confinement, authentication, replay, response integrity");
} finally {
  if(child && child.exitCode===null) {
    const stopped = once(child,"exit"); child.kill(); await stopped;
  }
  await rm(dir,{recursive:true,force:true});
}
