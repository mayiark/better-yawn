// Runs the relay's own logic on this Mac only (127.0.0.1), standing in for Cloudflare.
import http from "node:http";
import { waitingRoom } from "./waiting-room.mjs";
import { acceptKey, frame, readFrames } from "../../relay/ws.mjs";
import { RelayCore } from "../../relay/src/core.js";
import { macId } from "../../relay/src/protocol.js";

export async function startLocal() {
  const macs = new Map();
  const mac = (id) => {
    if (!macs.has(id)) {
      const store = new Map();
      const m = { sockets: new Map(), alarm: null };
      m.core = new RelayCore({
        ...waitingRoom(),
        get: async (k) => structuredClone(store.get(k)),
        put: async (k, v) => void store.set(k, structuredClone(v)),
        clear: async () => store.clear(),
        connected: (lane) => m.sockets.has(lane),
        lines: () => [],
        setAlarm: async (ms) => { clearTimeout(m.alarm); m.alarm = setTimeout(() => m.core.alarm(), Math.max(0, ms - Date.now())).unref(); },
        now: () => Date.now(),
        testMode: true,
        send: (lane, text) => { const s = m.sockets.get(lane); return s ? (s.write(frame(1, text, false)), true) : false; },
      });
      macs.set(id, m);
    }
    return macs.get(id);
  };
  const server = http.createServer(async (req, res) => {
    const id = await macId(req.headers.authorization);
    let text = "";
    for await (const chunk of req) text += chunk;
    const path = new URL(req.url, "http://x").pathname;
    const reply = !id ? { status: 401, body: { error: "unauthorized" } }
      : path === "/time" ? { status: 200, body: { now: Date.now() } }
      : path === "/send" ? await mac(id).core.send(text).then((r) => r.waiting ?? r)
      : path === "/rounds" ? await (req.method === "POST" ? mac(id).core.plan(text) : mac(id).core.results())
      : { status: 404, body: { error: "not_found" } };
    res.writeHead(reply.status, { "Content-Type": "application/json" }).end(JSON.stringify(reply.body));
  });
  server.on("upgrade", async (req, socket) => {
    socket.on("error", () => {});
    const id = await macId(req.headers.authorization);
    if (!id) return socket.end("HTTP/1.1 401 Unauthorized\r\n\r\n");
    const lane = new URL(req.url, "http://x").searchParams.get("lane");
    if (socket.destroyed) return;      // it hung up meanwhile, and its "close" is over
    const m = mac(id);
    m.sockets.get(lane)?.destroy();
    m.sockets.set(lane, socket);
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${acceptKey(req.headers["sec-websocket-key"])}\r\n\r\n`);
    await m.core.note("open", lane);
    let buffer = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      buffer = readFrames(Buffer.concat([buffer, chunk]), (op, data) => {
        if (op === 8) { // goodbye: answer it, then hang up
          if (m.sockets.get(lane) === socket) m.sockets.delete(lane);
          return socket.end(frame(8, data, false), () => socket.destroy());
        }
        if (op !== 1 || socket.writableEnded) return;
        if (data.toString() === "yawn-ping") socket.write(frame(1, "yawn-pong", false));
        else m.core.fromMac(lane, data.toString());
      });
    });
    socket.on("end", () => socket.destroy());
    socket.on("close", () => { if (m.sockets.get(lane) === socket) m.sockets.delete(lane); m.core.note("close", lane); });
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return { url: `http://127.0.0.1:${server.address().port}`, macs, stop: () => { server.closeAllConnections(); server.close(); for (const m of macs.values()) { clearTimeout(m.alarm); for (const s of m.sockets.values()) s.destroy(); } } };
}
