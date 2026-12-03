// The test page's driver: the import library "isolates_test" (what the page's links received: `wasmPages.got[id]`, a
// list of [kind, value]; their failures: `wasmPages.failed[id]`) and helpers for the tests' scenarios.
export function imports(ctx) {
  const page = ctx.page;
  page.got = {};
  page.failed = {};
  return {
    isolates_test: {
      got: (id, kind, value) => { (page.got[id] ??= []).push([kind, Number(value)]); },
      failed: (id, p, n) => { page.failed[id] = ctx.host.string(p, n); },
    },
  };
}

export function run(ctx) {
  const page = ctx.page;
  // a new task (no clamping of nested timeouts)
  const channel = new MessageChannel();
  const waiting = [];
  channel.port1.onmessage = () => waiting.shift()();
  page.yieldTask = () => new Promise((r) => { waiting.push(r); channel.port2.postMessage(null); });
  // poll link `id` by the export `poll` until `done()` or its failure; throws after `timeout` ms
  page.until = async (poll, id, done, timeout = 60000) => {
    const t0 = performance.now();
    for (;;) {
      const failed = poll(id);
      if (failed || done()) return failed;
      if (performance.now() - t0 > timeout) throw new Error(`timeout: link ${id} got ${JSON.stringify(page.got[id] ?? [])}`);
      await page.yieldTask();
    }
  };
}
