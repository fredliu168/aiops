import assert from 'node:assert/strict';
import { readFile, readdir } from 'node:fs/promises';
import Ajv2020 from 'ajv/dist/2020.js';
const read = async path => JSON.parse(await readFile(new URL(`../${path}`, import.meta.url), 'utf8'));
const ajv = new Ajv2020({ allErrors: true, strict: true });
const manifest = ajv.compile(await read('protocol/plugin-manifest.schema.json'));
const envelope = ajv.compile(await read('protocol/rpc.schema.json'));
const catalog = await read('protocol/method-catalog.json');
const methods = new Map();
for (const entry of catalog.methods) {
  assert(!methods.has(entry.method), `Duplicate method ${entry.method}`);
  assert(['server', 'local'].includes(entry.target));
  assert.equal(entry.requiresIdempotency, entry.mutates);
  assert(!entry.mutates || !entry.notificationAllowed);
  methods.set(entry.method, { ...entry, validate: ajv.compile(entry.paramsSchema) });
}
function validMessage(value) {
  if (!envelope(value)) return false;
  if (!('method' in value)) return true;
  const method = methods.get(value.method);
  if (!method || !method.validate(value.params)) return false;
  if (!('id' in value) && !method.notificationAllowed) return false;
  if (method.requiresIdempotency && !value.meta.idempotencyKey) return false;
  function validU64(obj) {
    if (!obj || typeof obj !== 'object') return true;
    return Object.entries(obj).every(([key, val]) => {
      if (['totalBytes', 'seq', 'outputOffset'].includes(key)) return typeof val === 'string' && BigInt(val) <= 18446744073709551615n;
      return validU64(val);
    });
  }
  return validU64(value.params);
}
let count = 0;
for (const item of await readdir(new URL('../examples/plugins/', import.meta.url), { withFileTypes: true })) {
  if (!item.isDirectory()) continue;
  const dir = item.name;
  const value = await read(`examples/plugins/${dir}/plugin.json`);
  assert(manifest(value), `${dir}: ${ajv.errorsText(manifest.errors)}`);
  for (const field of ['imports', 'exports']) {
    const ids = value[field].map(service => `${service.serviceId}@${service.apiMajor}`);
    assert.equal(new Set(ids).size, ids.length);
  }
  count++;
}
const messages = await read('examples/messages.json');
for (const value of messages) assert(validMessage(value), JSON.stringify(value));
const sample = await read('examples/plugins/file-manager/plugin.json');
let negatives = 0;
function rejectManifest(patch) { assert.equal(manifest({ ...sample, ...patch }), false); negatives++; }
for (const entry of ['../escape.js', 'dist/../escape.js', '/tmp/plugin.js', 'C:/plugin.js', 'dist\\plugin.js', 'dist/%2e%2e/escape.js', 'https://example.com/a.js']) rejectManifest({ entry });
rejectManifest({ runtime: 'wasi' });
rejectManifest({ permissions: [{ name: 'fs.write', scope: 'all-secrets' }] });
rejectManifest({ unknownPrivilege: true });
function rejectMessage(value) { assert.equal(validMessage(value), false); negatives++; }
const upload = messages.find(x => x.method === 'transfers.createUpload');
const mutate = fn => { const value = structuredClone(upload); fn(value); rejectMessage(value); };
mutate(x => delete x.meta.idempotencyKey);
mutate(x => delete x.id);
mutate(x => { x.params.totalBytes = '18446744073709551616'; });
mutate(x => { x.params.name = '../escape'; });
mutate(x => { x.params.totalBytes = 9007199254740992; });
mutate(x => { x.method = 'shell.fallback'; });
mutate(x => { x.meta.pluginId = 'forged.privileged.identity'; });
rejectMessage({ ...messages[0], result: {} });
rejectMessage({ ...messages[0], id: 1 });
rejectMessage(messages);
console.log(`PASS: ${count} manifests, ${messages.length} RPC examples, ${methods.size} method schemas, ${negatives} negative cases`);
console.log('Draft structural checks only; signing, authorization, isolation and reload require M0/M1 runtime tests.');
