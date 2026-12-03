import { createInterface } from 'node:readline';

const input = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
const send = (event, finish = false) => {
  const payload = JSON.stringify(event) + '\n';
  if (finish) process.stdout.write(payload, () => process.exit(0));
  else process.stdout.write(payload);
};

function identifiers(body) {
  const list = Array.isArray(body) ? body
    : Array.isArray(body?.data) ? body.data
    : Array.isArray(body?.models) ? body.models : [];
  return [...new Set(list.map(item => {
    const id = typeof item === 'string' ? item : item?.id ?? item?.name;
    return typeof id === 'string' ? id.trim() : '';
  }).filter(id => id && id.length <= 200))].slice(0, 500);
}

async function fetchModels({ endpoint, key }) {
  const headers = { accept: 'application/json' };
  if (key) headers.authorization = 'Bearer ' + key;
  const response = await fetch(endpoint + '/models', { headers, signal: AbortSignal.timeout(10000) });
  if (!response.ok) throw Error();
  const models = identifiers(await response.json());
  if (!models.length) throw Error();
  return models;
}

try {
  const request = JSON.parse((await input.next()).value);
  send({ models: await fetchModels(request) }, true);
} catch { send({ error: true }, true); }
