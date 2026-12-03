// The service's end in its Web Worker (WasmPages JS part of the worker's module): the imports "isolates" of
// `isolates_main`, the inbox of the page's messages (`arrived`, from `isolates_worker.mjs`) and the computation's
// failure, posted to the page once.
const inbox = [];
let wake = null, stopped = false;

export function arrived(bytes) {
  inbox.push(bytes);
  if (wake) {
    const w = wake;
    wake = null;
    w();
  }
}

export function failure(text) {
  if (!stopped) {
    stopped = true;
    postMessage({ failed: text });
  }
}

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
      postMessage({ bytes: b }, [b.buffer]);
    },
    fail: (p, n) => failure(ctx.host.string(p, n)),
    // suspending: until a message arrived (at once if one has); until the next task
    wait: new WebAssembly.Suspending(() => (inbox.length ? undefined : new Promise((r) => { wake = r; }))),
    pause: new WebAssembly.Suspending(() => new Promise((r) => { resume = r; channel.port2.postMessage(null); })),
  },
});
