// The QR codes on the SOP station cards. The expected matrices were compared module by module with a reference encoder
// (Kazuhiko Arase's QRCode, all sizes 1 to 10 and all 8 masks) when this was written: a change here must be re-checked.
// Run: node belgrade/tests/qr_check.mjs
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
const app = readFileSync(new URL('../web/app.js', import.meta.url), 'utf8');
const src = /function qrModules\([\s\S]*?\n}\n/.exec(app)[0];
const qrModules = new Function(`${src}return qrModules;`)();
const link = 'https://team.lafayette.rs/#/academy/sop?id=a0000000-0000-4000-8000-000000000001';
const CASES = [['A', 21, 'bc9009ae87ca68f1'], [link, 37, '3f01325a7ca525fb'], [link.repeat(3).slice(0, 213), 57, '461ca12f5c94bc8b']];
let bad = 0;
for (const [text, size, want] of CASES) {
  const m = qrModules(text);
  const got = createHash('sha256').update(m.map((r) => r.map((x) => (x ? 1 : 0)).join('')).join('\n')).digest('hex').slice(0, 16);
  if (m.length !== size || got !== want) { console.error(`QR differs for ${text.length} characters: size ${m.length}, ${got}`); bad++; }
}
if (bad) process.exit(1);
console.log(`qr: ${CASES.length} codes as expected.`);
