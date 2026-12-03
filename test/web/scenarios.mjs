// Open the page in <root> with the harness <harness>, evaluate each expression of the JSON file <scenarios> (an object
// of name => expression, which may `await`) in turn, print JSON { ready, error, results, logs }.
import { pathToFileURL } from 'node:url';
import { readFileSync } from 'node:fs';
const [harness, root, file] = process.argv.slice(2);
const { printFromPage } = await import(pathToFileURL(harness));
await printFromPage({ root }, async (s) => {
  const results = {};
  for (const [name, expression] of Object.entries(JSON.parse(readFileSync(file, 'utf8'))))
    results[name] = await s.eval(`(async () => { ${expression} })()`).catch((e) => ({ error: String(e) }));
  return { ready: await s.eval('wasmPages.ready'), error: await s.eval('wasmPages.error'), results };
});
