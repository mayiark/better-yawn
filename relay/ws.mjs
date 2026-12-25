// A very small WebSocket client on ordinary sockets, for check.mjs and the tests. Some of them need full control over
// what the connection does while the Mac sleeps. It only supports text messages of up to 64 KB that come in one piece.
import net from "node:net";
import tls from "node:tls";
import crypto from "node:crypto";

const GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
export const acceptKey = (key) => crypto.createHash("sha1").update(key + GUID).digest("base64");

export function frame(opcode, payload, masked) {
  const data = Buffer.from(payload);
  const head = data.length < 126 ? Buffer.from([0x80 | opcode, data.length]) : Buffer.alloc(4);
  if (data.length >= 126) {
    if (data.length > 65535) throw new Error("message too long");
    head[0] = 0x80 | opcode;
    head[1] = 126;
    head.writeUInt16BE(data.length, 2);
  }
  if (!masked) return Buffer.concat([head, data]);
  head[1] |= 0x80;
  const mask = crypto.randomBytes(4);
  for (let i = 0; i < data.length; i++) data[i] ^= mask[i % 4];
  return Buffer.concat([head, mask, data]);
}

// Takes every complete frame out of the buffer and returns what is left over.
export function readFrames(buffer, onFrame) {
  while (buffer.length >= 2) {
    const masked = (buffer[1] & 0x80) !== 0;
    let size = buffer[1] & 0x7f;
    let at = 2;
    if (size === 126) {
      if (buffer.length < 4) break;
      size = buffer.readUInt16BE(2);
      at = 4;
    } else if (size === 127) throw new Error("message too long");
    const total = at + (masked ? 4 : 0) + size;
    if (buffer.length < total) break;
    const data = Buffer.from(buffer.subarray(total - size, total));
    if (masked) for (let i = 0; i < size; i++) data[i] ^= buffer[at + (i % 4)];
    onFrame(buffer[0] & 0x0f, data);
    buffer = buffer.subarray(total);
  }
  return buffer;
}

// keepAlive: seconds of silence before macOS checks the connection, or 0 for never.
export function connect(address, { headers = {}, keepAlive = 0, onOpen, onText, onClose }) {
  const url = new URL(address);
  const secure = url.protocol === "wss:";
  const port = Number(url.port) || (secure ? 443 : 80);
  const socket = secure ? tls.connect({ host: url.hostname, port, servername: url.hostname, ALPNProtocols: ["http/1.1"] })
    : net.connect({ host: url.hostname, port });
  const key = crypto.randomBytes(16).toString("base64");
  let buffer = Buffer.alloc(0);
  let open = false;
  let closed = false;
  const finish = (why) => {
    if (closed) return;
    closed = true;
    clearTimeout(timer);
    socket.destroy();
    onClose?.(why);
  };
  const timer = setTimeout(() => finish("connect timeout"), 10_000);
  socket.once(secure ? "secureConnect" : "connect", () => {
    socket.setNoDelay(true);
    socket.setKeepAlive(keepAlive > 0, keepAlive * 1000);
    const lines = { Host: url.host, "User-Agent": "yawn-mac/1", Upgrade: "websocket", Connection: "Upgrade", "Sec-WebSocket-Key": key, "Sec-WebSocket-Version": "13", ...headers };
    socket.write(`GET ${url.pathname}${url.search} HTTP/1.1\r\n${Object.entries(lines).map(([k, v]) => `${k}: ${v}\r\n`).join("")}\r\n`);
  });
  socket.on("data", (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    try {
      if (!open) {
        const end = buffer.indexOf("\r\n\r\n");
        if (end < 0) return buffer.length > 16_384 ? finish("bad answer") : undefined;
        const answer = buffer.subarray(0, end).toString();
        if (!/^HTTP\/1\.1 101/.test(answer) || !answer.toLowerCase().includes(`sec-websocket-accept: ${acceptKey(key)}`.toLowerCase())) {
          return finish("refused: " + answer.split("\r\n")[0]);
        }
        open = true;
        clearTimeout(timer);
        buffer = buffer.subarray(end + 4);
        onOpen?.();
      }
      buffer = readFrames(buffer, (opcode, data) => {
        if (opcode === 1) onText?.(data.toString());
        else if (opcode === 9) socket.write(frame(10, data, true));
        else if (opcode === 8) finish("closed by server " + (data.length >= 2 ? data.readUInt16BE(0) : ""));
      });
    } catch (e) { finish(e.message); }
  });
  socket.on("error", (e) => finish(e.code || e.message));
  socket.on("close", () => finish("connection ended"));
  return {
    send: (text) => open && !closed && socket.write(frame(1, text, true)),
    close: () => finish("closed by us"),
  };
}
