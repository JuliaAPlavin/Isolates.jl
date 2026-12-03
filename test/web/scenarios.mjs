// Open the page in <root> with the harness <harness>, evaluate each expression of the JSON file <scenarios> (an object
// of name => expression, which may `await`) in turn, print JSON { results, logs }.
import { pathToFileURL } from 'node:url';
import { readFileSync } from 'node:fs';
const [harness, root, file] = process.argv.slice(2);
const { openPage } = await import(pathToFileURL(harness));
const s = await openPage({ root });
try {
  const results = {};
  for (const [name, expression] of Object.entries(JSON.parse(readFileSync(file, 'utf8'))))
    results[name] = await s.eval(`(async () => { ${expression} })()`).catch((e) => ({ error: String(e) }));
  console.log(JSON.stringify({ ready: await s.eval('wasmPages.ready'), error: await s.eval('wasmPages.error'), results, logs: s.logs }));
} finally {
  await s.close();
}
