// Stands in for the part of the worker that waits for a Mac's answer. See `press` in relay/src/worker.js.
export function waitingRoom(limit = 20_000) {
  const all = new Set();
  return {
    waiting: () => [...all],
    hold: (request) => new Promise((done) => {
      const end = (status, body) => { clearTimeout(timer); all.delete(one); done({ status, body }); };
      const one = { ...request, answer: (body) => end(200, body) };
      const timer = setTimeout(() => end(504, { ok: false, error: "mac_timeout", t: request.t }), limit);
      all.add(one);
    }),
  };
}
