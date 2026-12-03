// A service's Web Worker (named by its module): loads the module, runs `isolates_start`, then `isolates_tick` whenever
// a message arrived or the computation is busy, each in a task of its own so that the page's messages arrive between
// ticks. Its first failure is posted to the page as `{ failed }` and stops it.
import { load } from './wasm_pages.mjs';

const inbox = [];
let exports = null, stopped = false, scheduled = false, running = false;

const failure = (text) => {
  if (!stopped) {
    stopped = true;
    postMessage({ failed: text });
  }
};
// set before anything is awaited: no message is lost
onmessage = ({ data }) => { inbox.push(data.bytes); schedule(); };

const isolates = (host) => ({
  next: () => (inbox.length ? BigInt(inbox[0].length) : -1n),
  take: (p, n) => { host.bytes(p, n).set(inbox.shift()); },
  post: (p, n) => {
    const b = host.bytes(p, n).slice();
    postMessage({ bytes: b }, [b.buffer]);
  },
  fail: (p, n) => failure(host.string(p, n)),
});

// a new task: a message to ourselves (no clamping, unlike nested timeouts)
const self_channel = new MessageChannel();
self_channel.port1.onmessage = tick;

function schedule() {
  if (scheduled || running || stopped || exports === null) return;
  scheduled = true;
  self_channel.port2.postMessage(null);
}

async function tick() {
  scheduled = false;
  if (stopped) return;
  running = true;
  let busy = 0;
  try {
    busy = await exports.isolates_tick();   // a promise on a JSPI module
  } catch (e) {
    failure(String(e));
  }
  running = false;
  if (busy || inbox.length) schedule();
}

async function start() {
  try {
    const ctx = await load(self.name, { imports: (h) => ({ isolates: isolates(h) }), onError: (w, e) => failure(`${w}: ${e}`) });
    await ctx.exports.isolates_start();
    exports = ctx.exports;
    schedule();
  } catch (e) {
    failure(String(e));
  }
}
start();
