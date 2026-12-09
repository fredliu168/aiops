import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {mkdtemp,mkdir,writeFile,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {once} from 'node:events';
import {createServer} from 'node:net';
import {call,importSecret} from '../web/app.js';

async function freePort() {
  const server=createServer().listen(0,'127.0.0.1');
  await once(server,'listening');
  const port=server.address().port;
  await new Promise(resolve=>server.close(resolve));
  return port;
}
const dir=await mkdtemp(join(tmpdir(),'aiops-web-access-'));
const apiPort=await freePort(),webPort=await freePort();
const api=`http://127.0.0.1:${apiPort}`,web=`http://127.0.0.1:${webPort}`;
const secret=randomBytes(32).toString('hex');
let child;
async function stop(process) {
  if(process && process.exitCode===null) {process.kill();await once(process,'exit');}
}
try {
  await mkdir(join(dir,'data'));
  await writeFile(join(dir,'key'),secret,{mode:0o600});
  const environment={...process.env,LISTEN:`127.0.0.1:${apiPort}`,WEB_LISTEN:`127.0.0.1:${webPort}`,
    KEY_FILE:join(dir,'key'),FILE_ROOT:join(dir,'data'),BROWSE_HOME:join(dir,'data'),PLAYGROUND_DB:join(dir,'state.sqlite3')};
  child=spawn('target/debug/xingxun-aiops',[],{env:environment,stdio:['ignore','ignore','pipe']});
  let errors='';child.stderr.on('data',part=>errors+=part);
  let ready=false;
  for(let i=0;i<120;i++) {
    try {ready=(await fetch(api+'/health')).ok && (await fetch(web+'/health')).ok;} catch {}
    if(ready) break;
    await new Promise(resolve=>setTimeout(resolve,30));
  }
  assert.ok(ready,errors);
  for(const path of ['/','/account','/account.js','/app.js','/playground.js','/vendor/xterm.js',
    '/file-viewer/index.html','/xingxun.svg','/api/account/session','/api/account/hosts','/api/admin/users','/api/admin/audit']) {
    assert.equal((await fetch(api+path)).status,404,path);
    if(['/','/app.js','/playground.js','/vendor/xterm.js','/xingxun.svg'].includes(path)) assert.notEqual((await fetch(web+path)).status,404,`local ${path}`);
  }
  for(const path of ['/','/account','/api/account/login','/api/admin/users']) {
    const response=await fetch(api+path,{method:'POST',headers:{Host:'localhost','X-Real-IP':'127.0.0.1','X-Forwarded-For':'127.0.0.1',Origin:web}});
    assert.equal(response.status,404,`forged loopback ${path}`);
  }
  assert.match(await (await fetch(web)).text(),/星巡/);
  const key=await importSecret(secret);
  assert.ok((await call(key,{op:'home',path:'.',hide_hidden:true},api)).entries);
  assert.ok((await call(key,{op:'home',path:'.',hide_hidden:true},web)).entries);
  const invalid=await fetch(api+'/v1/call',{method:'POST',headers:{'Content-Type':'application/json'},body:'{}'});
  assert.equal(invalid.status,422);
  await stop(child);
  child=spawn('target/debug/xingxun-aiops',[],{env:{...environment,WEB_LISTEN:`0.0.0.0:${webPort}`},stdio:'ignore'});
  const [code]=await once(child,'exit');
  assert.notEqual(code,0,'public website bind must fail');
  console.log('PASS: public API has no website/account routes; local website works; forged headers cannot bypass; encrypted client calls work; public web bind rejected');
} finally {
  await stop(child);
  await rm(dir,{recursive:true,force:true});
}
