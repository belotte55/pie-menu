// Runs Kando's original TypeScript (type-stripped by Node 24) on tests/cases.json.
import { readFileSync } from 'fs';
const { fixFixedAngles, computeItemAngles } = await import(process.argv[2]);
for (const c of JSON.parse(readFileSync(new URL('./cases.json', import.meta.url)))) {
  const items = c.angles.map((a) => (a === null ? {} : { angle: a }));
  fixFixedAngles(items);
  const out = computeItemAngles(items, c.parent ?? undefined);
  console.log(out.map((a) => a.toFixed(4)).join(' '));
}
