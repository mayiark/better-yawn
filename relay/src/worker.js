// The Cloudflare side: checks the pass, finds that Mac's object and hands the work to RelayCore.
import { DurableObject } from "cloudflare:workers";
import { LANE, REGIONS, limitKey, macId } from "./protocol.js";
import { RelayCore } from "./core.js";

const json = (status, body) => Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
const MAX_BODY = 32_768;
const ROUTES = ["GET /time", "GET /mac", "POST /send", "POST /rounds", "GET /rounds"];

// Reads the body but gives up as soon as it is too big, whatever length the sender claims.
async function smallBody(request) {
  if (!request.body) return "";
  const decoder = new TextDecoder();
  let text = "";
  let size = 0;
  for await (const chunk of request.body) {
    size += chunk.byteLength;
    if (size > MAX_BODY) return null;
    text += decoder.decode(chunk, { stream: true });
  }
  return text + decoder.decode();
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/") return new Response("Yawn relay\n");
    const route = `${request.method} ${url.pathname}`;
    if (!ROUTES.includes(route)) return json(404, { ok: false, error: "not_found" });
    // The address is only used for this limit. It is never stored or logged by Yawn.
    const { success } = await env.LIMITER.limit({ key: limitKey(request.headers.get("CF-Connecting-IP")) });
    if (!success) return json(429, { ok: false, error: "rate_limited" });
    const id = await macId(request.headers.get("Authorization"));
    if (!id) return json(401, { ok: false, error: "unauthorized" });
    const region = url.searchParams.get("region") || "";
    const lane = url.searchParams.get("lane") || "main";
    if ((region && !REGIONS.includes(region)) || !LANE.test(lane)) return json(400, { ok: false, error: "bad_request" });
    const body = request.method === "POST" ? await smallBody(request) : undefined;
    if (body === null) return json(413, { ok: false, error: "too_big" });

    // With no region, Cloudflare puts the object near whoever connects first.
    const object = env.MAC.get(env.MAC.idFromName(`${region}:${id}`), region ? { locationHint: region } : {});
    const headers = new Headers(request.headers);
    headers.delete("Authorization");
    headers.delete("CF-Connecting-IP");
    headers.delete("Content-Length");
    try {
      return await object.fetch(request.url, { method: request.method, headers, body, cf: request.cf });
    } catch {
      return json(503, { ok: false, error: "unavailable" });
    }
  },
};

export class MacObject extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    const open = (lane) => ctx.getWebSockets(lane).find((s) => s.readyState === WebSocket.OPEN);
    this.core = new RelayCore({
      get: (key) => ctx.storage.get(key),
      put: (key, value) => ctx.storage.put(key, value),
      clear: () => ctx.storage.deleteAll(),
      connected: (lane) => !!open(lane),
      setAlarm: (ms) => ctx.storage.setAlarm(ms),
      now: () => Date.now(),
      testMode: env.TEST_MODE === "1",
      send(lane, text) {
        const socket = open(lane);
        if (!socket) return false;
        try { socket.send(text); return true; } catch { return false; }
      },
    });
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("yawn-ping", "yawn-pong"));
  }

  async fetch(request) {
    const url = new URL(request.url);
    if (url.pathname === "/time") return json(200, { now: Date.now(), colo: request.cf?.colo });
    if (url.pathname === "/mac") {
      if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return json(426, { ok: false, error: "bad_request" });
      const lane = url.searchParams.get("lane") || "main";
      for (const old of this.ctx.getWebSockets(lane)) old.close(4000, "replaced");
      const [client, server] = Object.values(new WebSocketPair());
      this.ctx.acceptWebSocket(server, [lane]);
      this.core.macConnected(lane);
      await this.core.note("open", lane);
      return new Response(null, { status: 101, webSocket: client });
    }
    const result = url.pathname === "/send" ? await this.core.send(await request.text())
      : request.method === "POST" ? await this.core.plan(await request.text())
      : await this.core.results();
    return json(result.status, result.body);
  }

  alarm() { return this.core.alarm(); }
  async webSocketMessage(socket, text) {
    if (!(await this.core.fromMac(this.ctx.getTags(socket)[0], text))) socket.close(4008, "too many messages");
  }
  webSocketClose(socket, code) { return this.core.note("close", this.ctx.getTags(socket)[0], code); }
  webSocketError(socket) { return this.core.note("error", this.ctx.getTags(socket)[0]); }
}
