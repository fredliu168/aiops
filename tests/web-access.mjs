import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {mkdtemp,mkdir,writeFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {once} from 'node:events';
import {createServer} from 'node:net';
import {call,importSecret} from '../web/app.js';

const server=createServer().listen(0,'127.0.0.1');
await once(server,'listening');
const port=server.address().port;
await new Promise(resolve=>server.close(resolve));
const dir=await mkdtemp(join(tmpdir(),'aiops-api-only-'));
const base=`http://127.0.0.1:${port}`;
const secret=randomBytes(32).toString('hex');
let child;
async function stop() { if(child && child.exitCode===null) { child.kill(); await once(child,'exit'); } }
try {
  await mkdir(join(dir,'data'));
  await writeFile(join(dir,'key'),secret,{mode:0o600});
  child=spawn('target/debug/xingxun-aiops',[],{env:{...process.env,LISTEN:`127.0.0.1:${port}`,KEY_FILE:join(dir,'key'),FILE_ROOT:join(dir,'data'),BROWSE_HOME:join(dir,'data'),PLAYGROUND_DB:join(dir,'state.sqlite3')},stdio:['ignore','ignore','pipe']});
  let errors=''; child.stderr.on('data',part=>errors+=part);
  let ready=false;
  for(let i=0;i<120;i++) { try { ready=(await fetch(base+'/health')).ok; } catch {} if(ready) break; await new Promise(resolve=>setTimeout(resolve,30)); }
  assert.ok(ready,errors);
  for(const path of ['/','/account','/app.js','/playground.js','/vendor/xterm.js','/file-viewer/index.html','/api/account/session']) assert.equal((await fetch(base+path)).status,404,path);
  const key=await importSecret(secret);
  assert.ok((await call(key,{op:'home',path:'.',hide_hidden:true},base)).entries);
  console.log('PASS: server exposes API without a hosted web interface; encrypted client calls work');
} finally { await stop(); await rm(dir,{recursive:true,force:true}); }
