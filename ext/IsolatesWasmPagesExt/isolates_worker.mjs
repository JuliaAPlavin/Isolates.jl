// A service's Web Worker (named by its module): loads the module and runs `isolates_main`, the computation's loop,
// which suspends while it waits. Its first failure is posted to the page as `{ failed }`.
import { load } from './wasm_pages.mjs';
import { arrived, failure } from './isolates_service.mjs';

// set before anything is awaited: no message is lost
onmessage = ({ data }) => arrived(data.bytes);

try {
  const ctx = await load(self.name, { onError: (what, e) => failure(`${what}: ${e}`) });
  await ctx.exports.isolates_main();
} catch (e) {
  failure(String(e));
}
