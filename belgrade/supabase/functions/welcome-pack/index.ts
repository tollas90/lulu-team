// The welcome pack of a new person: details and photos of their papers, sent from a private link before they have any account.
// Every call carries the link's secret (from the part of the address after #, which browsers never send to a server) and the
// 4-digit code. The database checks both, counts wrong tries (5 wrong = a pause of 15 minutes, 15 in all = the link is dead)
// and answers only about that one pack (public.welcome_in, service role only). Photos go into the private bucket hr-docs.
// Deploy with "Verify JWT" OFF: withSupabase checks the publishable key instead.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { withSupabase } from 'jsr:@supabase/server@^1';
import { decodeBase64 } from 'jsr:@std/encoding@^1/base64';

const ALLOWED = ['https://belgrade-backoffice.pages.dev', 'http://localhost:8765'];
const MAX = 6 * 1024 * 1024;
const SLOTS = ['id_front', 'id_back', 'passport', 'permit', 'health', 'diploma'];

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
// What the file really is, by its first bytes: never what the sender says.
export function kindOf(b: Uint8Array): [string, string] | null {
  if (b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff) return ['image/jpeg', 'jpg'];
  if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47) return ['image/png', 'png'];
  if (b[0] === 0x25 && b[1] === 0x50 && b[2] === 0x44 && b[3] === 0x46) return ['application/pdf', 'pdf'];
  return null;
}

const handler = withSupabase({ auth: 'publishable' }, async (req: Request, ctx: any) => {
  const headers = { ...cors(req), 'Content-Type': 'application/json', 'Cache-Control': 'no-store' };
  const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers });
  if (req.method !== 'POST') return reply({ status: 'gone' }, 404);
  if (Number(req.headers.get('content-length') ?? 0) > MAX * 1.4) return reply({ status: 'big' }, 413);
  const admin = ctx.supabaseAdmin;
  try {
    const { token, code, what, data } = await req.json();
    if (typeof token !== 'string' || !/^[0-9a-f]{64}$/.test(token) || typeof code !== 'string' || code.length > 8) return reply({ status: 'gone' });
    const call = async (w: string, d: unknown = {}) => {
      const { data: r, error } = await admin.rpc('welcome_in', { p_token: token, p_code: code, p_what: w, p_data: d });
      if (error) throw error;
      return r;
    };
    if (what !== 'file') return reply(await call(['save', 'send'].includes(what) ? what : 'open', data ?? {}));

    // The link is checked before anything is stored.
    const at = await call('open');
    if (!['sent', 'filled'].includes(at.status)) return reply(at);
    if (!SLOTS.includes(data?.slot) || !at.slots.includes(data.slot) || typeof data?.b64 !== 'string' || data.b64.length > MAX * 1.4) return reply({ status: 'bad' });
    const bytes = decodeBase64(data.b64), kind = kindOf(bytes);
    if (!kind || bytes.length > MAX) return reply({ status: 'badfile' });
    const path = `${at.person_id}/${data.slot}-${Date.now()}.${kind[1]}`;
    const { error } = await admin.storage.from('hr-docs').upload(path, bytes, { contentType: kind[0], upsert: false });
    if (error) throw error;
    const r = await call('file', { slot: data.slot, path, mime: kind[0], size: bytes.length });
    if (!['sent', 'filled'].includes(r.status)) await admin.storage.from('hr-docs').remove([path]);
    return reply(r);
  } catch (e) {
    console.error('welcome-pack failed', (e as Error)?.message ?? e);
    return reply({ status: 'error' }, 500);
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
