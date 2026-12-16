// Regenerates assets/simple-icons.json and assets/material-symbols.txt from the npm packages:
//   npm pack simple-icons material-symbols, untar each, then
//   node tools/icons.mjs <simple-icons/package> <material-symbols/package> assets
// (also copy material-symbols/package/material-symbols-rounded.woff2 to assets/, so names and font match)
import fs from 'fs';
const [si, ms, out] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(si + '/data/simple-icons.json', 'utf8'));
const rows = [];
for (const d of data) {
  const svg = fs.readFileSync(si + '/icons/' + d.slug + '.svg', 'utf8');
  const m = svg.match(/<path d="([^"]+)"/);
  if (m) rows.push([d.slug, d.title, d.hex, m[1]]);
}
fs.writeFileSync(out + '/simple-icons.json', JSON.stringify(rows));
const names = [...fs.readFileSync(ms + '/index.d.ts', 'utf8').matchAll(/"(.*?)"/g)].map(x => x[1]);
fs.writeFileSync(out + '/material-symbols.txt', names.join('\n') + '\n');
console.log(rows.length, names.length);
