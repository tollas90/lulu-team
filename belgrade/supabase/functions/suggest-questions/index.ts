// Test questions for the Academy, suggested by Claude from one procedure. Nothing is saved here: the questions go back to the
// page, where the person who writes the check keeps, changes or removes each one.
// The database decides who may ask, for which procedure and whether the monthly limit allows it (public.ai_sop_start), and
// keeps the cost of every request (public.ai_run_done). Secret to set: ANTHROPIC_API_KEY. It never leaves this function.
// Deploy with "Verify JWT" OFF: withSupabase checks the user's session instead.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { withSupabase } from 'jsr:@supabase/server@^1';
import { encodeBase64 } from 'jsr:@std/encoding@^1/base64';
import { suggest } from './core.ts';

const ALLOWED = ['https://belgrade-backoffice.pages.dev', 'http://localhost:8765'];
const MAX_PDF = 8 * 1024 * 1024;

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
    const body = await req.json();
    if (typeof body?.sop_id !== 'string' || !/^[0-9a-f-]{36}$/.test(body.sop_id)) return reply({ error: 'Choose the procedure first.' }, 400);
    const n = Math.min(8, Math.max(1, Math.round(Number(body.n)) || 8));
    const list = (v: unknown, max: number) => (Array.isArray(v) ? v : []).filter((x: unknown) => typeof x === 'string' && x.trim()).slice(0, max).map((x: string) => x.slice(0, 300));
    const have = list(body.have, 10), not = list(body.not, 20);
    const key = Deno.env.get('ANTHROPIC_API_KEY')?.trim();
    if (!key) return reply({ error: 'The Claude key is missing.' }, 503);

    // Asked with the person's own session: the database checks their rights and the limits.
    const { data: s, error } = await ctx.supabase.rpc('ai_sop_start', { p_sop: body.sop_id });
    if (error) {
      const own = ['42501', '22023'].includes(error.code);
      if (!own) console.error('ai_sop_start', error);
      return reply({ error: own ? error.message : 'This did not work. Try again in a minute.' }, own ? 403 : 500);
    }
    run = s.run;
    let pdf: string | null = null;
    if (s.pdf_path) {
      const { data: file, error: fe } = await admin.storage.from('sop-files').download(s.pdf_path);
      if (fe || !file) { await done(null, false); return reply({ error: 'The PDF could not be loaded.' }, 500); }
      if (file.size > MAX_PDF) { await done(null, false); return reply({ error: 'The PDF is too large. Up to 8 MB works.' }, 400); }
      pdf = encodeBase64(new Uint8Array(await file.arrayBuffer()));
    }
    const r = await suggest(key, { title: s.title, title_sr: s.title_sr, dept: s.dept, steps: s.steps, pdf }, { n, have, not });
    await done(r.used, r.questions.length > 0);
    if (!r.questions.length) { console.error('no questions', r.stop); return reply({ error: 'Claude found nothing to ask. Add more detail to the procedure, or try again.' }, 422); }
    return reply({ questions: r.questions });
  } catch (e: any) {
    console.error('suggest-questions failed', e?.status ?? '', e?.error?.error?.type ?? e?.name ?? '');
    await done(null, false);
    return reply({ error: 'Claude did not answer. Try again in a minute.' }, 502);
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
