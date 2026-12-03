// The page's imports "isolates" (WasmPages JS part): each connection a Web Worker running `isolates_worker.mjs` with
// the service's module, and the queue of what it sent: frames `{ bytes }`, or one failure `{ failed }` (its text,
// UTF-8), which stays at the head for good.
const workers = [];
const utf8 = new TextEncoder();

function start(name) {
  const queue = [];
  const worker = new Worker(new URL('isolates_worker.mjs', import.meta.url), { type: 'module', name });
  worker.onmessage = ({ data }) => queue.push(data.failed !== undefined ? { failed: utf8.encode(data.failed) } : { bytes: data.bytes });
  // (an error event without a message, as when the script does not load: the worker's name and the event's type)
  const onerror = (e) => { e.preventDefault(); queue.push({ failed: utf8.encode(e.message || `Worker ${name}: ${e.type} event`) }); };
  worker.onerror = onerror;
  worker.onmessageerror = onerror;
  workers.push({ worker, queue });
  return workers.length;
}

export function imports(ctx) {
  const host = ctx.host;
  const queue = (id) => workers[id - 1].queue;
  return {
    isolates: {
      connect: (p, n) => start(host.string(p, n)),
      send: (id, p, n) => {
        const b = host.bytes(p, n).slice();
        workers[id - 1].worker.postMessage({ bytes: b }, [b.buffer]);
      },
      next: (id, failed) => {
        const head = queue(id)[0];
        if (head === undefined) return -1n;
        if (head.failed) host.bytes(failed, 4).set([1, 0, 0, 0]);
        return BigInt((head.failed ?? head.bytes).length);
      },
      take: (id, p, n) => {
        const q = queue(id), head = q[0];
        host.bytes(p, n).set(head.failed ?? head.bytes);
        if (!head.failed) q.shift();
      },
    },
  };
}
