// The service's end in its Web Worker, the driver of the worker's module (run by WasmPages' `startWorker`): the inbox
// of the page's frames, the imports "isolates" of `isolates_main`, which runs the computation's loop, and its failure,
// posted to the page once as a failure frame.
import { failureFrame } from './isolates_frames.mjs';

const inbox = [];
let wake = null, stopped = false;

function failure(text) {
  if (stopped) return;
  stopped = true;
  const b = failureFrame(text);
  postMessage(b, [b.buffer]);
}

// failures outside `run`: loading the module, the module's own (its C module's abort)
export const fail = (what, err) => failure(`${what}: ${err}`);

// a new task: a message to ourselves (no clamping, unlike nested timeouts), after the tasks queued before it
const channel = new MessageChannel();
let resume = null;
channel.port1.onmessage = () => resume();

export const imports = (ctx) => ({
  isolates: {
    next: () => (inbox.length ? BigInt(inbox[0].length) : -1n),
    take: (p, n) => { ctx.host.bytes(p, n).set(inbox.shift()); },
    post: (p, n) => {
      const b = ctx.host.bytes(p, n).slice();
      postMessage(b, [b.buffer]);
    },
    fail: (p, n) => failure(ctx.host.string(p, n)),
    // suspending: until a message arrived (at once if one has); until the next task
    wait: new WebAssembly.Suspending(() => (inbox.length ? undefined : new Promise((r) => { wake = r; }))),
    pause: new WebAssembly.Suspending(() => new Promise((r) => { resume = r; channel.port2.postMessage(null); })),
  },
});

export async function run(ctx) {
  // (before anything is awaited: every message of the page, those that arrived while the module loaded too)
  onmessage = ({ data }) => {
    inbox.push(data);
    if (wake) {
      const w = wake;
      wake = null;
      w();
    }
  };
  try {
    await ctx.exports.isolates_main();
  } catch (e) {
    failure(String(e));
  }
}
