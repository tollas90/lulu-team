// Tries the audit helper with real Claude: pictures from the public web and made-up facts. Not part of the app: deployed for a few
// minutes as a function that only the database can call (send-push token), then retired again.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { createClient } from 'jsr:@supabase/supabase-js@2';
import { encodeBase64 } from 'jsr:@std/encoding@^1/base64';
import { compare, readPhoto, summary } from './core.ts';
Deno.serve(async (req) => {
  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);
  const { data: ok } = await admin.rpc('push_token_ok', { t: req.headers.get('x-push-token') ?? '' });
  if (ok !== true) return new Response('Not found', { status: 404 });
  const key = Deno.env.get('ANTHROPIC_API_KEY')!.trim();
  const get = async (url: string) => { const r = await fetch(url, { headers: { 'User-Agent': 'audit-try/1.0' } }); if (!r.ok) throw new Error(`${r.status} ${url}`); return encodeBase64(new Uint8Array(await r.arrayBuffer())); };
  return Response.json(await Promise.all((await req.json()).map(async (x: any) => { const t = Date.now(); try {
    const r = x.facts ? await summary(key, x.facts) : x.after ? await compare(key, x, await get(x.before), await get(x.after)) : await readPhoto(key, x, await get(x.photo));
    return { q: x.label, s: Math.round((Date.now() - t) / 100) / 10, cost: r.used.cost, stop: r.stop, out: r.out };
  } catch (e) { return { q: x.label, error: String((e as any)?.message ?? e).slice(0, 300) }; } })));
});
