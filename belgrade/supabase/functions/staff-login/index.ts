// Staff sign-in with name + PIN.
// The database checks the PIN and counts wrong tries (public.pin_login: 5 wrong = a pause of 15 minutes, doubling each time up to 8 hours).
// On success this function makes a one-time sign-in token for that person, which the page exchanges
// for a normal session. No email is sent. The service role key never leaves this function.
// The page calls it with the project's publishable key, before anyone is signed in, so deploy it with
// "Verify JWT" OFF: withSupabase checks the publishable key instead.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { withSupabase } from 'jsr:@supabase/server@^1';

const ALLOWED = ['https://belgrade-backoffice.pages.dev', 'http://localhost:8765'];
// One message for every mismatch, so the page never reveals who works where or who is a manager.
// A locked account gets the same answer too, so nobody can find out who is staff by locking names.
const NOT_RECOGNISED = 'Name or PIN not recognised. After 5 wrong tries sign-in pauses for a while. Check your name as your manager wrote it, or ask them to reset your PIN. Managers use the manager sign-in.';
const MESSAGES: Record<string, string> = {
  wrong: NOT_RECOGNISED,
  ambiguous: NOT_RECOGNISED,
  no_pin: NOT_RECOGNISED,
  use_manager_login: NOT_RECOGNISED,
  locked: NOT_RECOGNISED,
  no_restaurant: 'Pick your restaurant.',
};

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

const handler = withSupabase({ auth: 'publishable' }, async (req: Request, ctx: any) => {
  const headers = { ...cors(req), 'Content-Type': 'application/json' };
  const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers });
  if (req.method !== 'POST') return reply({ error: 'Not found' }, 404);
  try {
    const body = await req.json();
    const { restaurant, name, pin } = body;
    if (typeof restaurant !== 'string' || typeof name !== 'string' || typeof pin !== 'string'
        || name.trim().length < 3 || name.length > 120 || !/^\d{4,6}$/.test(pin)) {
      return reply({ error: 'Enter your full name and your 4 to 6 digit PIN.' }, 400);
    }
    const admin = ctx.supabaseAdmin;   // server-side only; bypasses row level security

    // At most 30 tries per connection in 15 minutes, whatever names are typed.
    const ip = (req.headers.get('cf-connecting-ip') ?? req.headers.get('x-forwarded-for')?.split(',')[0] ?? '').trim();
    const { data: allowed, error: le0 } = await admin.rpc('login_allowed', { ip });
    if (le0) throw le0;
    if (allowed === false) return reply({ error: 'Too many tries from this connection. Wait 15 minutes, or ask your manager.' }, 429);

    // Bot check, once a Cloudflare Turnstile secret is set for this function (Edge Functions > Secrets: TURNSTILE_SECRET).
    const tsSecret = Deno.env.get('TURNSTILE_SECRET');
    if (tsSecret) {
      const form = new FormData();
      form.append('secret', tsSecret); form.append('response', String(body.turnstile ?? '')); if (ip) form.append('remoteip', ip);
      const v = await fetch('https://challenges.cloudflare.com/turnstile/v0/siteverify', { method: 'POST', body: form }).then((r) => r.json()).catch(() => ({ success: false }));
      if (!v.success) return reply({ error: 'The robot check did not pass. Reload the page and try again.' }, 400);
    }

    const { data: r, error } = await admin.rpc('pin_login', { rcode: restaurant, uname: name, upin: pin });
    if (error) throw error;
    if (r.status !== 'ok') {
      // the same short pause for every failure makes guessing slower
      await new Promise((ok) => setTimeout(ok, 600));
      return reply({ error: MESSAGES[r.status] ?? MESSAGES.wrong }, 401);
    }

    let email: string | null = r.email;
    const firstTime = !r.user_id;
    if (firstTime) {
      // First PIN sign-in: give the person a sign-in account. Its address is never written to.
      // Someone who was a manager and is staff again already has this account: reuse it.
      email = `staff-${r.person_id}@pin.lafayette.rs`;
      const { error: ue } = await admin.auth.admin.createUser({
        email, email_confirm: true, user_metadata: { full_name: r.full_name, pin_login: true },
      });
      if (ue && !/already|exists/i.test(ue.message ?? '') && (ue as any).code !== 'email_exists') throw ue;
    }
    if (!email) throw new Error('Person has a sign-in without an email');

    const { data: link, error: ge } = await admin.auth.admin.generateLink({ type: 'magiclink', email });
    if (ge) throw ge;
    if (firstTime) {
      const { error: le } = await admin.from('people').update({ user_id: link.user.id }).eq('id', r.person_id).is('user_id', null);
      if (le) throw le;
    }
    return reply({ token_hash: link.properties.hashed_token });
  } catch (e) {
    console.error('staff-login failed', e);
    return reply({ error: 'Sign-in is not working right now. Try again, or ask your manager.' }, 500);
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
