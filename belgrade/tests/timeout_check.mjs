// The page gives up on a request after 15 seconds, but Claude needs 20 to 60: those requests must get longer, in both files.
import { readFileSync } from 'node:fs';
let bad = 0;
for (const f of ['web/app.js', 'web/door.js']) {
  const src = readFileSync(new URL('../' + f, import.meta.url), 'utf8').match(/function timedFetch[\s\S]*?\n}/)[0];
  const limit = (url) => { let ms; new Function('AbortSignal', 'fetch', src + ';return timedFetch')({ timeout: (x) => { ms = x; } }, () => 0)(url); return ms; };
  const b = 'https://x.supabase.co/';
  for (const [u, ok] of [[b + 'functions/v1/suggest-questions', (x) => x >= 120000], [b + 'functions/v1/ask-assistant', (x) => x >= 120000], [b + 'rest/v1/rpc/whoami', (x) => x === 15000], [b + 'functions/v1/staff-login', (x) => x === 15000]])
    if (!ok(limit(u))) { bad++; console.error(f, u, limit(u)); }
}
console.log(bad ? 'TIMEOUT CHECK FAILED' : 'timeout check ok'); process.exit(bad ? 1 : 0);
