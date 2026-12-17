import net from "node:net";

const [listenAddress, listenPortText, upstreamHost, upstreamPortText] = process.argv.slice(2);
const listenPort = Number(listenPortText);
const upstreamPort = Number(upstreamPortText);

function validPort(port) {
  return Number.isInteger(port) && port > 0 && port <= 65535;
}

if (!upstreamHost || !validPort(listenPort) || !validPort(upstreamPort)) {
  console.error("Usage: node lan-relay.mjs <listen-address> <listen-port> <upstream-host> <upstream-port>");
  process.exit(1);
}

// Forward raw TCP so TLS (and its certificate) stays end to end. This lets a
// device that cannot join a VPN reach a server through a computer that can.
const server = net.createServer(client => {
  const upstream = net.connect({ host: upstreamHost, port: upstreamPort });
  const close = () => {
    client.destroy();
    upstream.destroy();
  };
  client.on("error", close);
  upstream.on("error", close);
  client.pipe(upstream);
  upstream.pipe(client);
});

server.on("error", error => {
  console.error(`lan-relay: ${error.message}`);
  process.exitCode = 1;
});

server.listen(listenPort, listenAddress, () => {
  console.log(`Forwarding ${listenAddress}:${listenPort} -> ${upstreamHost}:${upstreamPort}`);
});
