// guide.md -> guide.ts: every [[button or page name]] gets its Serbian name from the app itself, so Izi never names a button that is not there.
// Run after changing guide.md or a name in the app: node belgrade/supabase/functions/ask-assistant/build_guide.mjs   (with --check it only compares)
import { readFileSync, writeFileSync } from 'node:fs';
globalThis.localStorage = { getItem: () => 'sr', setItem() {} };
const at = (p) => new URL(p, import.meta.url), web = at('../../../web/');
const src = readFileSync(new URL('i18n.js', web), 'utf8'), app = readFileSync(new URL('app.js', web), 'utf8');
const { tr } = await import('data:text/javascript;base64,' + Buffer.from(src).toString('base64'));
let bad = 0;
const text = readFileSync(at('guide.md'), 'utf8').replace(/\[\[(.+?)\]\]/g, (_, en) => {
  const sr = tr(en);
  if (!app.includes(en) || !sr) { bad++; console.error('not in the app or without Serbian:', en); }
  return `«${en} / ${sr}»`;
});
for (const [, p] of text.matchAll(/#(\/[a-z/-]+)/g)) if (!app.includes(`'${p}'`)) { bad++; console.error('no such page:', p); }
const out = `// Made by build_guide.mjs from guide.md. Change guide.md, not this file.\nexport const GUIDE = ${JSON.stringify(text)};\n`;
if (process.argv.includes('--check')) { if (readFileSync(at('guide.ts'), 'utf8') !== out) { bad++; console.error('guide.ts is old: run build_guide.mjs'); } } else writeFileSync(at('guide.ts'), out);
console.log(bad ? 'GUIDE CHECK FAILED' : 'guide ok'); process.exit(bad ? 1 : 0);
