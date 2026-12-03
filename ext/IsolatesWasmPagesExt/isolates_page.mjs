// The page's imports "isolates" (WasmPages JS part): each connection a Web Worker running the service's module
// (WasmPages' `wasm_pages_worker.mjs`), and the queue of the frames it sent. A failure frame (kind 0), the worker's or
// one made of its error event, stays at the head for good.
import { failureFrame } from './isolates_frames.mjs';

const workers = [];
const isFailure = (frame) => frame[0] === 0 && frame[1] === 0 && frame[2] === 0 && frame[3] === 0;

function start(name) {
  const queue = [];
  const worker = new Worker(new URL('wasm_pages_worker.mjs', import.meta.url), { type: 'module', name });
  worker.onmessage = ({ data }) => queue.push(data);
  // (an error event without a message, as when the script does not load: the worker's name and the event's type)
  const onerror = (e) => { e.preventDefault(); queue.push(failureFrame(e.message || `Worker ${name}: ${e.type} event`)); };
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
        workers[id - 1].worker.postMessage(b, [b.buffer]);
      },
      next: (id) => (queue(id).length ? BigInt(queue(id)[0].length) : -1n),
      take: (id, p, n) => {
        const q = queue(id), head = q[0];
        host.bytes(p, n).set(head);
        if (!isFailure(head)) q.shift();
      },
    },
  };
}
