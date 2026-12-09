// Playground smoke test: configuration, saved sessions, encrypted streaming and
// one tool round-trip against a local OpenAI-compatible fake model.
import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {randomBytes} from "node:crypto";
import {mkdtemp,mkdir,writeFile} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {once} from "node:events";
import {createServer} from "node:net";
import http from "node:http";
import {call,importSecret} from "../web/app.js";

const reply = "当前内存使用率 **32%**。\n\n| 项目 | 值 |\n|---|---|\n| 已用 | 1.2 GiB |";
const toolReply = "命令执行完成，输出为 TOOL_OK。";

function sse(res, body){
  const model = "fake-model";
  const chunk = delta => "data: " + JSON.stringify({
    id:"chatcmpl-1",object:"chat.completion.chunk",created:0,model,
    choices:[{index:0,delta,finish_reason:null}],
  }) + "\n\n";
  const finish = reason => "data: " + JSON.stringify({
    id:"chatcmpl-1",object:"chat.completion.chunk",created:0,model,
    choices:[{index:0,delta:{},finish_reason:reason}],
    usage:{prompt_tokens:12,completion_tokens:20,total_tokens:32},
  }) + "\n\n";
  if (body.messages.some(m=>m.role==="tool" || m.role==="toolResult")) {
    // Second round after a tool result.
    const answer = JSON.stringify(body).includes("FILE_TOOL_OK")
      ? "文件内容为 FILE_TOOL_OK。"
      : toolReply;
    let i = 0;
    const timer = setInterval(()=>{
      if (i < answer.length) res.write(chunk({content:answer[i++]}));
      else { clearInterval(timer); res.write(finish("stop")); res.write("data: [DONE]\n\n"); res.end(); }
    }, 2);
    return;
  }
  if (JSON.stringify(body.messages.filter(m=>m.role==="user").at(-1)).includes("读取文件")) {
    res.write(chunk({role:"assistant",content:null,tool_calls:[
      {index:0,id:"call_2",type:"function",function:{name:"read_text_file",arguments:""}},
    ]}));
    res.write(chunk({tool_calls:[
      {index:0,function:{arguments:JSON.stringify({path:"hello.txt"})}},
    ]}));
    res.write(finish("tool_calls"));
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  if (JSON.stringify(body.messages.filter(m=>m.role==="user").at(-1)).includes("测试工具")) {
    const diagnostic = body.messages.at(-1).content.toString().includes("磁盘") || JSON.stringify(body.messages.at(-1).content).includes("磁盘");
    const names = (body.tools || []).map(tool => tool.function.name);
    const suggestion = names.includes("run_command");
    if (suggestion) assert.ok(!names.includes("shell"));
    res.write(chunk({role:"assistant",content:null,tool_calls:[
      {index:0,id:"call_1",type:"function",function:{name:suggestion?"run_command":"shell",arguments:""}},
    ]}));
    res.write(chunk({tool_calls:[
      {index:0,function:{arguments:JSON.stringify({command:diagnostic?"df -h":"printf TOOL_OK"})}},
    ]}));
    res.write(finish("tool_calls"));
    res.write("data: [DONE]\n\n");
    res.end();
    return;
  }
  res.write(chunk({role:"assistant",content:""}));
  res.write(chunk({reasoning_content:"正在整理查询结果"}));
  for (const part of reply) res.write(chunk({content:part}));
  res.write(finish("stop"));
  res.write("data: [DONE]\n\n");
  res.end();
}

const model = http.createServer((req,res)=>{
  let raw = "";
  req.on("data", chunk => raw += chunk);
  req.on("end", ()=>{
    if (req.url === "/v1/models") {
      res.writeHead(200,{"content-type":"application/json"});
      return res.end(JSON.stringify({data:[{id:"fake-model"}]}));
    }
    if (req.url !== "/v1/chat/completions") { res.writeHead(404); return res.end(); }
    res.writeHead(200,{"content-type":"text/event-stream; charset=utf-8"});
    sse(res, JSON.parse(raw));
  });
});
model.listen(0,"127.0.0.1");
await once(model,"listening");
const endpoint = "http://127.0.0.1:" + model.address().port + "/v1";

const probe = createServer().listen(0,"127.0.0.1");
await once(probe,"listening");
const port = probe.address().port;
await new Promise(resolve => probe.close(resolve));
const base = "http://127.0.0.1:" + port;
const dir = await mkdtemp(join(tmpdir(),"xingxun-aiops-playground-"));
const secret = randomBytes(32).toString("hex");
await mkdir(join(dir,"data"));
await writeFile(join(dir,"data","hello.txt"),"FILE_TOOL_OK");
await writeFile(join(dir,"key"),secret,{mode:0o600});
const child = spawn("target/debug/xingxun-aiops",[],{env:{...process.env,
  LISTEN:"127.0.0.1:"+port,WEB_LISTEN:"",KEY_FILE:join(dir,"key"),BROWSE_HOME:join(dir,"data"),FILE_ROOT:join(dir,"data"),
  PLAYGROUND_DB:join(dir,"playground.sqlite3")}});
try {
  let ready = false;
  for (let i=0;i<100;i++) {
    try { ready = (await fetch(base + "/health")).ok; } catch {}
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve,30));
  }
  assert.ok(ready);
  const key = await importSecret(secret);
  const op = body => call(key,body,base);

  assert.deepEqual(await op({op:"playground_config"}), {endpoint:"",model:"",hasKey:false,desktopDiagnostics:true,models:[]});
  await op({op:"playground_save_config",endpoint,model:"fake-model",key:"test-key",models:["fake-model"]});
  const saved = await op({op:"playground_config"});
  assert.equal(saved.hasKey,true);
  assert.equal(saved.model,"fake-model");
  // A missing key keeps the stored credential for the same endpoint.
  await op({op:"playground_save_config",endpoint,model:"fake-model",models:["fake-model"]});
  assert.equal((await op({op:"playground_config"})).hasKey,true);
  assert.deepEqual(await op({op:"playground_models",endpoint}), {models:["fake-model"]});

  const session = {id:"session-1",title:"测试会话",messages:[
    {role:"user",text:"你好"},
    {role:"assistant",text:"你好！"},
  ]};
  await op({op:"playground_save_session",...session});
  assert.equal((await op({op:"playground_sessions"})).length,1);
  assert.equal((await op({op:"playground_session",id:"session-1"})).title,"测试会话");
  await op({op:"playground_delete_session",id:"session-1"});
  assert.equal((await op({op:"playground_sessions"})).length,0);

  async function chat(text, options = {}) {
    const offering = await fetch(base + "/v1/challenge", {method:"POST"});
    assert.ok(offering.ok);
    const {challenge} = await offering.json();
    const encoder = new TextEncoder();
    const decoder = new TextDecoder();
    const derive = direction => crypto.subtle.deriveKey(
      {name:"HKDF",hash:"SHA-256",salt:encoder.encode(challenge),
       info:encoder.encode("api-ssh/v1/" + direction)},
      key, {name:"AES-GCM",length:256}, false, ["encrypt","decrypt"]);
    const requestKey = await derive("request");
    const responseKey = await derive("response");
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const sealed = await crypto.subtle.encrypt({name:"AES-GCM",iv},requestKey,
      encoder.encode(JSON.stringify({...options,model:"fake-model",messages:[{role:"user",text}]})));
    const response = await fetch(base + "/v1/playground", {method:"POST",
      headers:{"Content-Type":"application/json"},
      body:JSON.stringify({challenge,iv:Buffer.from(iv).toString("base64"),
        data:Buffer.from(sealed).toString("base64")})});
    assert.equal(response.status,200);
    assert.match(response.headers.get("content-type"),/ndjson/);
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
    let buffer = "", sequence = 0, streamed = "", done = null;
    const events = [];
    for (;;) {
      const {done:closed, value} = await reader.read();
      if (closed) break;
      buffer += value;
      let newline;
      while ((newline = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0,newline);
        buffer = buffer.slice(newline + 1);
        if (!line) continue;
        const envelope = JSON.parse(line);
        assert.equal(envelope.challenge,challenge);
        const iv = Buffer.from(envelope.iv,"base64");
        assert.equal(iv.length,12);
        assert.equal(iv.readBigUInt64BE(4),BigInt(sequence));
        sequence++;
        const plain = await crypto.subtle.decrypt(
          {name:"AES-GCM",iv},responseKey,Buffer.from(envelope.data,"base64"));
        const event = JSON.parse(decoder.decode(plain));
        events.push(event);
        if (event.type === "delta") streamed += event.text;
        if (event.type === "error") throw Error(event.message);
        if (event.type === "done") done = event;
      }
    }
    assert.ok(done, "stream must end with a done event");
    return {events, streamed, done};
  }

  const plain = await chat("你好");
  assert.ok(plain.events.findIndex(e=>e.type==="thinking" && e.text==="正在整理查询结果") >= 0);
  assert.equal(plain.streamed, reply);
  assert.equal(plain.done.text, reply);
  assert.ok(plain.events.some(event => event.type === "begin"));
  assert.ok(plain.done.meta.output > 0);

  const tool = await chat("请测试工具调用");
  assert.ok(tool.events.some(event => event.type === "tool" && event.name.includes("shell")));
  assert.ok(tool.done.text.includes("TOOL_OK"), "tool output should reach the model");

  const desktop = await chat("请测试工具调用", {desktop_diagnostics:true});
  assert.ok(desktop.events.some(event => event.command === "printf TOOL_OK"));
  const report = await chat("请测试工具调用：磁盘", {desktop_diagnostics:true});
  assert.ok(report.events.some(event => event.name === "诊断完成" && event.detail.includes("Filesystem")));
  const file = await chat("请读取文件", {desktop_diagnostics:true});
  assert.ok(file.events.some(event => event.type === "tool" && event.name.includes("read_text_file")));
  assert.ok(file.done.text.includes("FILE_TOOL_OK"), "file tool content should reach the model");
  console.log("Playground tests passed");
} finally {
  child.kill();
  model.close();
}
