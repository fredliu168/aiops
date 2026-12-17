// Exercise the real client transports against a temporary, untrusted certificate.
// Pass through HTTP/1.1 and WebSocket frames unchanged to the loopback Rust fixture.
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { connect } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createServer } from 'node:tls';

const [target, command, ...args] = process.argv.slice(2);
const match = /^127\.0\.0\.1:(\d+)$/.exec(target);
if (!match || !command) throw new Error('Expected a loopback server and smoke test command');

const dir = mkdtempSync(join(tmpdir(), 'xingxun-https-'));
const key = join(dir, 'key.pem');
const cert = join(dir, 'cert.pem');
try {
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes',
    '-days', '1', '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
    '-keyout', key, '-out', cert], {stdio: 'pipe'});
  const server = createServer({key: readFileSync(key), cert: readFileSync(cert)}, client => {
    const upstream = connect(Number(match[1]), '127.0.0.1');
    client.on('error', () => upstream.destroy());
    upstream.on('error', () => client.destroy());
    client.on('close', () => upstream.destroy());
    client.pipe(upstream).pipe(client);
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const url = 'https://127.0.0.1:' + server.address().port;
    const child = spawn(command, args, {
      stdio: 'inherit', env: {...process.env, TEST_HTTPS_URL: url},
    });
    const [code] = await once(child, 'exit');
    process.exitCode = code ?? 1;
  } finally {
    server.close();
  }
} finally {
  rmSync(dir, {recursive: true, force: true});
}
