// Claude helps with an audit: { what: 'photo' | 'compare' | 'summary' }. The database decides who may ask and holds the monthly
// limit (public.ai_audit_*_start, asked with the person's own session); this function loads the photos and asks Claude.
// Names in notes are taken out before anything is sent. Secret to set: ANTHROPIC_API_KEY.
// Deploy with "Verify JWT" OFF: withSupabase checks the user's session instead.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { withSupabase } from 'jsr:@supabase/server@^1';
import { encodeBase64 } from 'jsr:@std/encoding@^1/base64';
import { masker } from '../ask-assistant/core.ts';
import { compare, readPhoto, summary } from './core.ts';

const ALLOWED = ['https://belgrade-backoffice.pages.dev', 'http://localhost:8765'];
const UUID = /^[0-9a-f-]{36}$/;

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
    const b = await req.json(), id = (v: unknown) => typeof v === 'string' && UUID.test(v);
    const key = Deno.env.get('ANTHROPIC_API_KEY')?.trim();
    if (!key) return reply({ error: 'The Claude key is missing.' }, 503);
    const ask = b?.what === 'photo' && id(b.entry) && typeof b.item === 'string' && typeof b.path === 'string' ? ['ai_audit_photo_start', { p_entry: b.entry, p_item: b.item, p_path: b.path }]
      : b?.what === 'compare' && id(b.fix) ? ['ai_audit_compare_start', { p_fix: b.fix }]
      : b?.what === 'summary' && id(b.entry) ? ['ai_audit_summary_start', { p_entry: b.entry }] : null;
    if (!ask) return reply({ error: 'Not found' }, 400);
    const { data: s, error } = await ctx.supabase.rpc(ask[0], ask[1]);
    if (error) {
      const own = ['42501', '22023', '23514'].includes(error.code);
      if (!own) console.error(ask[0], error);
      return reply({ error: own ? error.message : 'This did not work. Try again in a minute.' }, own ? 403 : 500);
    }
    if (s.look) return reply({ look: s.look });
    if (s.summary) return reply({ summary: s.summary });
    run = s.run;
    const photo = async (path: string) => {
      const { data, error: e } = await admin.storage.from('audit-photos').download(path);
      if (e || !data || data.size > 4e6) throw Object.assign(new Error('photo'), { photo: true });
      return encodeBase64(new Uint8Array(await data.arrayBuffer()));
    };
    if (b.what === 'photo') {
      const r = await readPhoto(key, s, await photo(s.path));
      await done(r.used, !!r.out);
      return r.out ? reply({ photo: r.out }) : reply({ error: 'Claude did not answer. Try again in a minute.' }, 502);
    }
    const { data: people, error: pe } = await admin.from('people').select('id, full_name').order('id').limit(5000);
    if (pe) throw pe;
    const { hide } = masker(people);
    if (b.what === 'compare') {
      const [x, y] = await Promise.all([photo(s.before), photo(s.after)]);
      const r = await compare(key, { label: s.label, label_sr: s.label_sr, note: hide(s.note ?? ''), fix_note: hide(s.fix_note ?? '') }, x, y);
      const look = r.out && { fix_photo: s.after, ...r.out };
      if (look) await admin.rpc('ai_audit_keep', { p_run: run, p_fix: b.fix, p_entry: null, p_data: look });
      await done(r.used, !!look);
      return look ? reply({ look }) : reply({ error: 'Claude did not answer. Try again in a minute.' }, 502);
    }
    const { run: _, ...facts } = s;
    facts.items = facts.items.map((q: any) => ({ ...q, note: q.note ? hide(q.note) : undefined }));
    const r = await summary(key, facts);
    const sum = r.out && { at: new Date().toISOString(), ...r.out };
    if (sum) await admin.rpc('ai_audit_keep', { p_run: run, p_fix: null, p_entry: b.entry, p_data: sum });
    await done(r.used, !!sum);
    return sum ? reply({ summary: sum }) : reply({ error: 'Claude did not answer. Try again in a minute.' }, 502);
  } catch (e: any) {
    console.error('audit-helper failed', e?.status ?? '', e?.error?.error?.type ?? e?.name ?? '');
    await done(null, false);
    return reply({ error: e?.photo ? 'This photo is no longer kept' : 'Claude did not answer. Try again in a minute.' }, 502);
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
