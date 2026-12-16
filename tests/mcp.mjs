import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {randomBytes} from "node:crypto";
import {mkdtemp,mkdir,writeFile,rm,readFile} from "node:fs/promises";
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
const dir = await mkdtemp(join(tmpdir(),"xingxun-mcp-"));
const secret = randomBytes(32).toString("hex");
let child;
try {
  await mkdir(join(dir,"data"));
  await mkdir(join(dir,"home"));
  await mkdir(join(dir,"bin"));
  await writeFile(join(dir,"key"),secret,{mode:0o600});
  await writeFile(join(dir,"bin","docker"),`#!/bin/sh
case "$1" in
  container)
    if [ "$2" = "ls" ]; then echo '{"ID":"demo","Names":"demo","State":"running"}'; else echo "$*"; fi ;;
  image)
    if [ "$2" = "ls" ]; then echo '{"ID":"image-demo","Repository":"demo","Tag":"latest"}'; else echo "$*"; fi ;;
  logs) echo "log line" ;;
esac
`,{mode:0o755});
  child = spawn("target/debug/xingxun-aiops",[],{
    env:{...process.env,PATH:join(dir,"bin")+":"+process.env.PATH,LISTEN:"127.0.0.1:"+port,KEY_FILE:join(dir,"key"),FILE_ROOT:join(dir,"data"),BROWSE_HOME:join(dir,"home")},
  });
  let ready = false;
  for(let i=0;i<100;i++) {
    try {ready = (await fetch(base + "/health")).ok;} catch {}
    if(ready) break;
    await new Promise(resolve=>setTimeout(resolve,30));
  }
  assert.ok(ready, "server did not start");
  const admin = await importSecret(secret);

  // The encrypted client API manages the MCP key; the plaintext key is shown once.
  const initial = await call(admin,{op:"mcpkeystatus"},base);
  assert.equal(initial.configured,false);
  const created = await call(admin,{op:"mcpkeyset",expires_in:3600},base);
  const mcpKey = created.key;
  assert.match(mcpKey,/^mcp_[0-9a-f]{64}$/);
  assert.equal(created.status.configured,true);
  assert.equal(created.status.expired,false);
  assert.ok(!JSON.stringify(created.status).includes(mcpKey), "status must not contain the full key");
  assert.equal((await call(admin,{op:"mcpkeystatus"},base)).configured,true);
  await assert.rejects(call(admin,{op:"mcpkeyset",key:"too-short"},base),/访问密钥/);
  await assert.rejects(call(admin,{op:"mcpkeyset",key:secret},base),/管理密钥/);

  let messageId = 0;
  async function post(body,{key=mcpKey,path="/mcp",headers={}}={}) {
    const response = await fetch(base+path,{
      method:"POST",
      headers:{
        "content-type":"application/json",
        accept:"application/json, text/event-stream",
        ...(key?{authorization:`Bearer ${key}`}:{}),
        ...headers,
      },
      body:JSON.stringify(body),
    });
    const text = await response.text();
    let data = null;
    if(text) {
      if((response.headers.get("content-type")||"").includes("text/event-stream")) {
        const line = text.split("\n").find(line=>line.startsWith("data: "));
        assert.ok(line, "SSE response should include a data line");
        data = JSON.parse(line.slice(6));
      } else {
        data = JSON.parse(text);
      }
    }
    return {status:response.status,data,text,headers:response.headers};
  }
  function rpc(body,options) {return post(body,options);}
  async function tool(name,args={}) {
    const reply = await rpc({jsonrpc:"2.0",id:++messageId,method:"tools/call",params:{name,arguments:args}});
    assert.equal(reply.status,200,reply.text);
    assert.ok(reply.data.result,reply.text);
    return reply.data.result;
  }
  function value(result) {
    assert.equal(result.isError,false,result.content?.[0]?.text);
    return JSON.parse(result.content[0].text);
  }

  assert.equal((await post({jsonrpc:"2.0",id:1,method:"initialize",params:{}},{key:null})).status,401);
  const wrong = await post({jsonrpc:"2.0",id:1,method:"ping"},{key:"mcp_"+("0".repeat(64))});
  assert.equal(wrong.status,401);
  assert.equal(wrong.headers.get("www-authenticate"),'Bearer realm="xingxun-mcp"');
  assert.equal((await fetch(base+"/mcp")).status,405);

  const initialized = await rpc({jsonrpc:"2.0",id:1,method:"initialize",params:{protocolVersion:"2025-06-18",capabilities:{},clientInfo:{name:"mcp-test",version:"1"}}});
  assert.equal(initialized.status,200,initialized.text);
  assert.equal(initialized.data.result.protocolVersion,"2025-06-18");
  assert.ok(initialized.data.result.capabilities.tools);
  assert.equal(initialized.data.result.serverInfo.name,"xingxun-aiops");
  const notification = await post({jsonrpc:"2.0",method:"notifications/initialized"});
  assert.equal(notification.status,202);
  assert.equal(notification.text,"");

  const listed = await rpc({jsonrpc:"2.0",id:2,method:"tools/list"});
  assert.equal(listed.status,200);
  const names = listed.data.result.tools.map(item=>item.name);
  for(const expected of ["server_status","list_directory","read_file","download_file","write_file","delete_path","move_path","execute_command","docker_start","docker_remove","container_logs"]) {
    assert.ok(names.includes(expected),`missing tool ${expected}: ${names}`);
  }
  assert.equal(new Set(names).size,names.length);

  const command = value(await tool("execute_command",{command:"printf 'mcp-ok'"}));
  assert.equal(command.code,0);
  assert.equal(command.stdout,"mcp-ok");
  const timeout = value(await tool("execute_command",{command:"sleep 3",timeout_seconds:1}));
  assert.equal(timeout.timed_out,true);
  const traversed = await tool("write_file",{path:"../key",content:"bad"});
  assert.equal(traversed.isError,true);

  const written = value(await tool("write_file",{path:"notes/mcp.txt",content:"hello mcp",create_parents:true}));
  assert.equal(written.bytes,9);
  const read = value(await tool("read_file",{path:"notes/mcp.txt"}));
  assert.equal(read.encoding,"utf8");
  assert.equal(read.content,"hello mcp");
  const binary = Buffer.from([0,1,2,3,255]).toString("base64");
  value(await tool("write_file",{path:"notes/raw.bin",content:binary,encoding:"base64"}));
  assert.deepEqual(await readFile(join(dir,"data/notes/raw.bin")),Buffer.from([0,1,2,3,255]));
  const downloaded = value(await tool("download_file",{path:"notes/raw.bin"}));
  assert.equal(downloaded.data,binary);
  assert.equal(downloaded.eof,true);
  assert.equal(downloaded.total,5);
  const partial = value(await tool("download_file",{path:"notes/raw.bin",offset:2,length:2}));
  assert.equal(partial.data,Buffer.from([2,3]).toString("base64"));
  assert.equal(partial.next,4);
  assert.equal(partial.eof,false);

  // Docker control uses the docker CLI; a stub validates the exact argv.
  const containers = value(await tool("docker_containers"));
  assert.equal(containers[0].Names,"demo");
  const images = value(await tool("docker_images"));
  assert.equal(images[0].Repository,"demo");
  assert.equal(value(await tool("docker_start",{id:"demo"})),"container start demo");
  assert.equal(value(await tool("docker_restart",{id:"demo"})),"container restart demo");
  assert.equal(value(await tool("docker_stop",{id:"demo"})),"container stop demo");
  assert.equal(value(await tool("docker_remove",{id:"demo",force:true})),"container rm -f demo");
  assert.equal(value(await tool("docker_remove_image",{id:"demo:latest"})),"image rm demo:latest");
  assert.equal(value(await tool("container_logs",{id:"demo",tail:5})),"log line");
  assert.equal((await tool("docker_start",{id:"--force"})).isError,true);

  const listing = value(await tool("list_directory",{path:"notes"}));
  assert.ok(listing.entries.some(entry=>entry.name==="mcp.txt"));
  assert.equal((await tool("write_file",{path:"notes/mcp.txt",content:"changed"})).isError,true);
  value(await tool("write_file",{path:"notes/mcp.txt",content:"changed",overwrite:true}));
  assert.equal(value(await tool("read_file",{path:"notes/mcp.txt"})).content,"changed");
  value(await tool("move_path",{path:"notes/mcp.txt",target:"."}));
  assert.equal(value(await tool("read_file",{path:"mcp.txt"})).content,"changed");
  value(await tool("delete_path",{path:"mcp.txt"}));
  assert.equal((await tool("read_file",{path:"mcp.txt"})).isError,true);

  // The key may also travel in the path for clients that cannot set headers.
  const pathKey = await post({jsonrpc:"2.0",id:3,method:"ping"},{key:null,path:"/mcp/"+encodeURIComponent(mcpKey)});
  assert.equal(pathKey.status,200);
  const sse = await post(
    {jsonrpc:"2.0",id:4,method:"ping"},
    {headers:{accept:"text/event-stream"}},
  );
  assert.equal(sse.status,200);
  assert.ok(sse.headers.get("content-type").startsWith("text/event-stream"));

  const parseError = await fetch(base+"/mcp",{method:"POST",headers:{authorization:`Bearer ${mcpKey}`,"content-type":"application/json"},body:"{"});
  assert.equal(parseError.status,200);
  assert.equal((await parseError.json()).error.code,-32700);
  const batch = await rpc([{jsonrpc:"2.0",id:5,method:"ping"}]);
  assert.equal(batch.data.error.code,-32600);
  const unknown = await rpc({jsonrpc:"2.0",id:6,method:"missing/method"});
  assert.equal(unknown.data.error.code,-32601);
  const unknownTool = await rpc({jsonrpc:"2.0",id:7,method:"tools/call",params:{name:"nope",arguments:{}}});
  assert.equal(unknownTool.data.error.code,-32602);

  // Expiry, reset and delete all take effect immediately for the AI key.
  await call(admin,{op:"mcpkeyexpiry",expires_at:Math.floor(Date.now()/1000)-1},base);
  assert.equal((await call(admin,{op:"mcpkeystatus"},base)).expired,true);
  assert.equal((await rpc({jsonrpc:"2.0",id:8,method:"ping"})).status,401);
  const reset = await call(admin,{op:"mcpkeyreset",expires_in:3600},base);
  assert.notEqual(reset.key,mcpKey);
  assert.equal((await rpc({jsonrpc:"2.0",id:9,method:"ping"})).status,401);
  const afterReset = await post({jsonrpc:"2.0",id:10,method:"ping"},{key:reset.key});
  assert.equal(afterReset.status,200);
  const custom = "custom-mcp-key-0123456789abcdef0";
  const customSet = await call(admin,{op:"mcpkeyset",key:custom},base);
  assert.equal(customSet.key,custom);
  assert.equal((await post({jsonrpc:"2.0",id:11,method:"ping"},{key:custom})).status,200);
  const removed = await call(admin,{op:"mcpkeydelete"},base);
  assert.equal(removed.deleted,true);
  assert.equal((await call(admin,{op:"mcpkeystatus"},base)).configured,false);
  assert.equal((await post({jsonrpc:"2.0",id:12,method:"ping"},{key:custom})).status,401);

  console.log("PASS: MCP key lifecycle, Bearer auth, JSON-RPC, tools, file upload/download, command execution, expiry/reset/delete");
} finally {
  if(child && child.exitCode===null) {
    const stopped = once(child,"exit"); child.kill(); await stopped;
  }
  await rm(dir,{recursive:true,force:true});
}
