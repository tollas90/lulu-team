// Staff sign-in with name + PIN.
// The database checks the PIN and counts wrong tries (public.pin_login: 5 wrong = a pause of 15 minutes, at most 30 minutes).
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
  expired: 'This PIN has expired: PINs given by someone else work for 7 days. Ask HR for a new one.',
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
    const newPin = body.new_pin ?? null;
    if (typeof restaurant !== 'string' || typeof name !== 'string' || typeof pin !== 'string'
        || name.trim().length < 3 || name.length > 120 || !/^\d{4,6}$/.test(pin)) {
      return reply({ error: 'Enter your full name and your 4 to 6 digit PIN.' }, 400);
    }
    if (newPin !== null && (typeof newPin !== 'string' || !/^\d{6}$/.test(newPin))) {
      return reply({ error: 'Your new PIN must be 6 digits.', status: 'bad_new_pin' }, 400);
    }
    const admin = ctx.supabaseAdmin;   // server-side only; bypasses row level security

    // At most 30 tries per connection in 15 minutes, whatever names are typed.
    // The address the platform saw: Cloudflare's header, else the last x-forwarded-for entry (added by the
    // proxy in front of the function; the first entries come from the client and can be made up).
    // An empty address is limited as one shared bucket in login_allowed.
    const ip = (req.headers.get('cf-connecting-ip') ?? req.headers.get('x-forwarded-for')?.split(',').map((x) => x.trim()).filter(Boolean).pop() ?? '').trim();
    const { data: allowed, error: le0 } = await admin.rpc('login_allowed', { ip });
    if (le0) throw le0;
    if (allowed === false) return reply({ error: 'Too many tries from this connection. Wait 15 minutes, or ask your manager.' }, 429);

    // A Cloudflare Turnstile bot check can be added here together with its widget on the staff page (not built yet).

    const { data: r, error } = await admin.rpc('pin_login', { rcode: restaurant, uname: name, upin: pin, new_pin: newPin });
    if (error) throw error;
    // A PIN set by a manager works once: the person must choose their own before signing in.
    if (r.status === 'choose_pin') return reply({ status: 'choose_pin' });
    if (r.status === 'bad_new_pin') {
      return reply({ status: 'bad_new_pin', error: 'Choose 6 digits that are not easy to guess (not 123456, 111111 or your old PIN).' }, 400);
    }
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
    // A good sign-in gives back one try, so a team sharing one connection is not locked out by successes.
    await admin.rpc('login_succeeded', { ip });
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
