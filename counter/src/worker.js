// Counts Macs that use Yawn: how many messages came per day, model and version, and how many of them were the first from
// an installation. Only the day is kept, not the time. But Cloudflare can bring back older states of this storage for up to
// 30 days, and they show roughly when a message came. It also keeps samples of the requests to this address for up to 31 days,
// which can be searched by internet address. There is no way to read the numbers from outside.
import { DurableObject } from "cloudflare:workers";
import { limitKey, networkKey } from "../../relay/src/protocol.js";

// The only message there is, to the letter. So nobody can leave other text here. Yawn says "first" once
// per installation: after removing and installing it again, or for a second user, the same Mac says it once more.
const MESSAGE = /^\{"model":"((?:Mac|MacBookAir|MacBookPro|Macmini|iMac)\d{1,2},\d{1,2})","version":"(\d{1,2}\.\d{1,2}\.\d{1,2})"(,"first":true)?\}$/;
const LONGEST = 64;
// Different models and versions in one day. Made-up ones can't fill the storage: after this many, new ones are "other".
const MOST_ROWS = 500;

const answer = (status) => new Response(null, { status });

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    if (pathname !== "/") return answer(404);
    if (request.method === "GET") return new Response("Counts how many Macs use Yawn. See https://github.com/starlit-sh/yawn\n");
    if (request.method !== "POST") return answer(405);
    // The address is only used for this limit. Yawn never stores or logs it.
    const address = request.headers.get("CF-Connecting-IP"), network = networkKey(address);
    if (!(await env.PER_ADDRESS.limit({ key: limitKey(address) })).success) return answer(429);
    if (network && !(await env.PER_NETWORK.limit({ key: network })).success) return answer(429);
    const length = Number(request.headers.get("Content-Length"));
    if (!(length > 0 && length <= LONGEST)) return answer(400);
    const message = MESSAGE.exec(await request.text());
    if (!message) return answer(400);
    await env.COUNTS.getByName("all").add(message[1], message[2], message[3] ? 1 : 0);
    return answer(204);
  },
};

export class Counts extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS counts (day TEXT, model TEXT, version TEXT, messages INTEGER, new_macs INTEGER, PRIMARY KEY (day, model, version)) WITHOUT ROWID");
  }

  // The day is the one it is here, in UTC. A Mac can't choose it. All days together are the total, so none may ever be deleted.
  add(model, version, isFirst) {
    const { sql } = this.ctx.storage;
    const day = new Date().toISOString().slice(0, 10);
    const raise = (...row) => sql.exec("UPDATE counts SET messages = messages + 1, new_macs = new_macs + ? WHERE day = ? AND model = ? AND version = ? RETURNING 1", isFirst, day, ...row).toArray().length > 0;
    // "other" is only there once the day is full.
    if (raise(model, version) || raise("other", "other")) return;
    const { rows } = sql.exec("SELECT count(*) AS rows FROM counts WHERE day = ?", day).one();
    sql.exec("INSERT INTO counts VALUES (?, ?, ?, 1, ?)", day, ...(rows < MOST_ROWS ? [model, version] : ["other", "other"]), isFirst);
  }
}
