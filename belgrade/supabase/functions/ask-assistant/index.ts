// Izi, the assistant of head office in Messages. Read only. The database decides who may ask and holds the monthly limit
// (public.ai_ask_start) and keeps the cost (public.ai_run_done). Questions and answers are not stored or logged here: the
// conversation lives on the person's own device. Secret to set: ANTHROPIC_API_KEY. It never leaves this function.
// Deploy with "Verify JWT" OFF: withSupabase checks the user's session instead.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { withSupabase } from 'jsr:@supabase/server@^1';
import { ask, masker, type Page, type Turn } from './core.ts';
import { lookups, type Waits } from './look.ts';

const ALLOWED = ['https://belgrade-backoffice.pages.dev', 'http://localhost:8765'];

function cors(req: Request) {
  const origin = req.headers.get('origin') ?? '';
  const ok = ALLOWED.includes(origin) || /^https:\/\/[a-z0-9]+\.belgrade-backoffice\.pages\.dev$/.test(origin);
  return {
    'Access-Control-Allow-Origin': ok ? origin : ALLOWED[0],
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Vary': 'Origin',
  };
}

const line = (v: unknown, max: number) => (typeof v === 'string' ? v.replace(/\s+/g, ' ').trim().slice(0, max) : '');

// The app's own list of what waits. The browser wrote it, so it is cut to known fields and sizes.
function waits(x: any, places: string[], hide: (t: string) => string): Waits {
  if (!x || !Array.isArray(x.items)) return null;
  const num = (v: unknown) => (Number.isInteger(v) && (v as number) > 0 && (v as number) < 10000 ? (v as number) : undefined);
  return { missing: x.missing === true, items: x.items.slice(0, 80).map((i: any) => ({
    who: i?.who === 'managers' ? 'managers' as const : 'you' as const, when: ['act now', 'today', 'later'].includes(i?.when) ? i.when : 'later',
    what: hide(line(i?.what, 200)), ...(line(i?.more, 1) ? { more: hide(line(i.more, 200)) } : {}), ...(places.includes(i?.restaurant) ? { restaurant: i.restaurant } : {}),
    times: num(i?.times), days: num(i?.days), ...(i?.overdue === true ? { overdue: true } : {}), ...(/^#\/[a-z0-9/-]*(\?[a-z0-9=&-]{1,120})?$/i.test(i?.link ?? '') ? { link: i.link } : {}),
  })).filter((i: any) => i.what) };
}

const handler = withSupabase({ auth: 'user' }, async (req: Request, ctx: any) => {
  const headers = { ...cors(req), 'Content-Type': 'application/json' };
  const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers });
  if (req.method !== 'POST') return reply({ error: 'Not found' }, 404);
  const admin = ctx.supabaseAdmin;
  let run: string | null = null;
  const done = async (u: { in: number; out: number; cost: number } | null, ok: boolean) => {
    if (!run) return;
    const { error } = await admin.rpc('ai_run_done', { p_run: run, p_in: u?.in ?? 0, p_out: u?.out ?? 0, p_cost: u?.cost ?? 0, p_ok: ok });
    if (error) console.error('ai_run_done', error);
    run = null;
  };
  try {
    const body = await req.json();
    // The last turns only; a conversation starts with a question and ends with one.
    let turns: Turn[] = (Array.isArray(body?.turns) ? body.turns : []).filter((x: any) => (x?.r === 'u' || x?.r === 'a') && typeof x.t === 'string' && x.t.trim())
      .slice(-13).map((x: any) => ({ r: x.r, t: x.t.trim().slice(0, x.r === 'u' ? 2000 : 6000) }));
    while (turns.length && turns[0].r !== 'u') turns = turns.slice(1);
    if (!turns.length || turns.at(-1)!.r !== 'u') return reply({ error: 'Write a question first.' }, 400);
    const pages: Page[] = (Array.isArray(body?.pages) ? body.pages : []).slice(0, 60).map((p: any) => ({ h: line(p?.h, 60), name: line(p?.name, 80), desc: line(p?.desc, 140) })).filter((p: Page) => /^\/[a-z0-9/-]*$/.test(p.h) && p.name);
    const key = Deno.env.get('ANTHROPIC_API_KEY')?.trim();
    if (!key) return reply({ error: 'The Claude key is missing.' }, 503);

    // Asked with the person's own session: the database checks who they are and the limits.
    const { data: s, error } = await ctx.supabase.rpc('ai_ask_start');
    if (error) {
      const own = ['42501', '22023'].includes(error.code);
      if (!own) console.error('ai_ask_start', error);
      return reply({ error: own ? error.message : 'This did not work. Try again in a minute.' }, own ? 403 : 500);
    }
    run = s.run;
    const { data: people, error: pe } = await admin.from('people').select('id, full_name').order('id').limit(5000);
    if (pe) throw pe;   // without the names nothing may go out
    const { hide, show } = masker(people);
    const r = await ask(key, { role: s.role, today: s.today, restaurants: s.restaurants, pages, lang: body?.lang === 'en' ? 'en' : 'sr' },
      turns.map((x) => ({ r: x.r, t: hide(x.t) })), lookups({ db: ctx.supabase, restaurants: s.restaurants, hide, now: waits(body?.now, s.restaurants.map((x: any) => x.name), hide) }));
    await done(r.used, !!r.text);
    if (!r.text) { console.error('no answer', r.stop); return reply({ error: r.stop === 'refusal' ? 'Izi cannot help with this one.' : 'Izi did not answer. Try again in a minute.' }, 422); }
    return reply({ text: show(r.text) });
  } catch (e: any) {
    console.error('ask-assistant failed', e?.status ?? '', e?.error?.error?.type ?? e?.name ?? '');
    await done(null, false);
    return reply({ error: 'Izi did not answer. Try again in a minute.' }, 502);
  }
});

export default {
  async fetch(req: Request) {
    if (req.method === 'OPTIONS') return new Response('ok', { headers: cors(req) });
    const res = await handler(req);
    const out = new Response(res.body, res);
    for (const [k, v] of Object.entries(cors(req))) out.headers.set(k, v);
    return out;
  },
};
