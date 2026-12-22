// English leak check: every literal passed to trText('…') in app.js has a Serbian entry in i18n.js.
// Run: node belgrade/tests/i18n_check.mjs  (CI runs it with the page checks)
import { readFileSync } from 'node:fs';
const here = new URL('../web/', import.meta.url);
const app = readFileSync(new URL('app.js', here), 'utf8');
const i18n = readFileSync(new URL('i18n.js', here), 'utf8');
const keys = new Set([...i18n.matchAll(/^\s*(?:'((?:[^'\\]|\\.)*)'|"((?:[^"\\]|\\.)*)"):/gm)].map((m) => (m[1] ?? m[2]).replace(/\\(['"])/g, '$1')));
const used = new Set([...app.matchAll(/trText\(\s*(['"])((?:(?!\1)[^\\]|\\.)*)\1\s*\)/g)].map((m) => m[2].replace(/\\(['"])/g, '$1')));
const missing = [...used].filter((k) => !keys.has(k));
if (missing.length) { console.error(`Missing Serbian for ${missing.length}:\n` + missing.map((k) => '  ' + k).join('\n')); process.exit(1); }
// one privacy notice for the sign-in screen and the app
for (const f of ['app.js', 'door.js']) {
  const src = readFileSync(new URL(f, here), 'utf8');
  if (!/from '\.\/privacy\.js'/.test(src) || /function privacyHtml\(/.test(src)) { console.error(`${f} must use the privacy notice from privacy.js`); process.exit(1); }
}
console.log(`i18n: all ${used.size} trText strings have Serbian.`);
