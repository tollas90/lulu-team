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
// Long fixed paragraphs are translated by the page walker, not trText: each must still find its Serbian
// (round 30: a changed sentence with an old key showed the payroll rules in English).
globalThis.localStorage ??= { getItem: () => 'sr', setItem() {} };
const { toSr } = await import('data:text/javascript,' + encodeURIComponent(i18n));
const english = [...app.matchAll(/<p\b[^<>`]*>([^<>`$]{80,})<\/p>/g)].map((m) => m[1]).filter((t) => !/[čćšžđ]/i.test(t) && / (the|and|are) /.test(toSr(t)));
if (english.length) { console.error(`No Serbian for ${english.length} paragraph(s):\n` + english.map((t) => '  ' + t).join('\n')); process.exit(1); }
// Safari before iOS 16.4 refuses a whole file for one look-behind, and the app stays on "Loading…" (round 88).
for (const f of ['app.js', 'door.js', 'i18n.js', 'privacy.js', 'config.js', 'sw.js', 'welcome.js']) {
  if (/\(\?<[=!]/.test(readFileSync(new URL(f, here), 'utf8'))) { console.error(`${f}: a look-behind in a regular expression breaks older iPhones`); process.exit(1); }
}
// The privacy notice is for signed-in people only (Zsolt, 24 Dec): the app has it, the sign-in pages do not.
const src = readFileSync(new URL('app.js', here), 'utf8');
if (!/from '\.\/privacy\.js'/.test(src) || /function privacyHtml\(/.test(src)) { console.error('app.js must use the privacy notice from privacy.js'); process.exit(1); }
if (/privacy/i.test(readFileSync(new URL('door.js', here), 'utf8'))) { console.error('door.js must not show the privacy notice'); process.exit(1); }
console.log(`i18n: all ${used.size} trText strings have Serbian.`);
