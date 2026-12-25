// HR gives a manager their sign-in: no email is sent (the group has no mail server for the app).
// The caller must be signed in with the strong manager sign-in and rank above the person (an owner can do anyone but themself).
// The function makes the account, or sets a new temporary password on an existing one, and returns the
// temporary password once. On first sign-in the app makes the person choose their own password and set up the 2-step code.
// With reset_phone: true and a reason, an owner or group HR takes off the old 2-step code and passkeys instead (new or lost phone);
// the password stays, and the person sets up a new code at their next sign-in.
// The secret key stays inside this function. Deploy with "Verify JWT" OFF: withSupabase checks the user's session instead.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { withSupabase } from 'jsr:@supabase/server@^1';

const ALLOWED = ['https://belgrade-backoffice.pages.dev', 'http://localhost:8765'];
const ORDER = ['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner'];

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

// 16 characters with upper, lower, a number and a symbol; no look-alikes (0/O, 1/l/I).
function tempPassword() {
  const sets = ['ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnpqrstuvwxyz', '23456789', '!#%+=?@'];
  const all = sets.join('');
  const rnd = (n: number) => crypto.getRandomValues(new Uint32Array(1))[0] % n;
  const chars = sets.map((s) => s[rnd(s.length)]);
  while (chars.length < 16) chars.push(all[rnd(all.length)]);
  for (let i = chars.length - 1; i > 0; i--) { const j = rnd(i + 1); [chars[i], chars[j]] = [chars[j], chars[i]]; }
  return chars.join('');
}

const handler = withSupabase({ auth: 'user' }, async (req: Request, ctx: any) => {
  const headers = { ...cors(req), 'Content-Type': 'application/json' };
  const reply = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers });
  if (req.method !== 'POST') return reply({ error: 'Not found' }, 404);
  try {
    const { person_id, reset_phone, reason } = await req.json();
    if (typeof person_id !== 'string' || !/^[0-9a-f-]{36}$/.test(person_id)) return reply({ error: 'Which person?' }, 400);

    // Who is asking, as the database sees them (their own session, row level security applies).
    const { data: caller, error: we } = await ctx.supabase.rpc('whoami');
    if (we) throw we;
    if (!caller?.person_id || !caller.strong) return reply({ error: 'Sign in with your manager sign-in and 2-step code first.' }, 403);
    if (caller.person_id === person_id) return reply({ error: reset_phone ? 'You cannot do this for yourself. Ask an owner.' : 'You cannot give yourself a new password here. Use Sign-in and security.' }, 403);

    const admin = ctx.supabaseAdmin;
    const { data: p, error: pe } = await admin.from('people').select('id, full_name, email, restaurant_id, user_id, end_date, group_chef, head_chef, sous_chef').eq('id', person_id).maybeSingle();
    if (pe) throw pe;
    if (!p) return reply({ error: 'Person not found.' }, 404);
    if (p.end_date && p.end_date < new Date().toISOString().slice(0, 10)) return reply({ error: 'This person has left.' }, 400);
    if (!p.email) return reply({ error: 'Add their email first.' }, 400);
    const { data: roles, error: re } = await admin.from('role_assignments').select('role, restaurant_id').eq('person_id', person_id);
    if (re) throw re;
    const theirRank = Math.max(0, ...roles.map((r: any) => ORDER.indexOf(r.role)));
    // The chefs have no role above staff but sign in like a manager.
    if (theirRank === 0 && !p.group_chef && !p.head_chef && !p.sous_chef) return reply({ error: 'Staff sign in with their name and a PIN. Give them manager access first.' }, 400);

    if (reset_phone === true) {
      const why = typeof reason === 'string' ? reason.trim().slice(0, 200) : '';
      if (why.length < 5) return reply({ error: 'Write the reason, for example: new phone' }, 400);
      if (!p.user_id) return reply({ error: 'They have no sign-in yet. Make a temporary password first.' }, 400);
      // Who may do it is decided in the database, which also writes it to the audit trail and tells the owners.
      const { data: may, error: me } = await ctx.supabase.rpc('start_phone_reset', { pid: person_id, why });
      if (me) throw me;
      if (may !== true) return reply({ error: 'Only an owner or group HR above this person\'s level can do this.' }, 403);
      const { data: f, error: fe } = await admin.auth.admin.mfa.listFactors({ userId: p.user_id });
      if (fe) throw fe;
      // A passkey on the old phone signs in without the code, so it goes too.
      const { data: keys, error: ke } = await admin.auth.admin.passkey.listPasskeys({ userId: p.user_id });
      if (ke) throw ke;
      for (const x of f?.factors ?? []) {
        const { error } = await admin.auth.admin.mfa.deleteFactor({ userId: p.user_id, id: x.id });
        if (error) throw error;
      }
      for (const x of keys ?? []) {
        const { error } = await admin.auth.admin.passkey.deletePasskey({ userId: p.user_id, passkeyId: x.id });
        if (error) throw error;
      }
      // The old phone gets no more notices.
      const { error: ne } = await admin.from('push_subscriptions').delete().eq('person_id', p.id);
      if (ne) throw ne;
      const { error: oe } = await admin.rpc('end_sessions', { uid: p.user_id });
      if (oe) throw oe;
      console.log('manager 2-step reset', { person: p.id, by: caller.person_id });
      return reply({ ok: true });
    }

    // The rank check runs in the database with the caller's own session, so someone who has left
    // (or whose roles no longer apply) is refused there; it also writes the reset to the audit trail.
    const { data: allowed, error: ae } = await ctx.supabase.rpc('start_login_reset', { pid: person_id });
    if (ae) throw ae;
    if (allowed !== true) return reply({ error: 'Only someone above this person\'s level, at HR level, can do this.' }, 403);

    const password = tempPassword();
    const meta = { temp_password: true, full_name: p.full_name };
    let userId: string | null = p.user_id;
    if (userId) {
      const { error } = await admin.auth.admin.updateUserById(userId, { email: p.email, email_confirm: true, password, user_metadata: meta });
      if (error) throw error;
    } else {
      const { data, error } = await admin.auth.admin.createUser({ email: p.email, email_confirm: true, password, user_metadata: meta });
      if (error && ((error as any).code === 'email_exists' || /already/i.test(error.message ?? ''))) {
        // An account with this email exists but is not linked yet: find it and set the password.
        let found: any = null;
        for (let page = 1; page <= 20 && !found; page++) {
          const { data: list, error: lerr } = await admin.auth.admin.listUsers({ page, perPage: 200 });
          if (lerr) throw lerr;
          found = list.users.find((u: any) => (u.email ?? '').toLowerCase() === p.email.toLowerCase());
          if (list.users.length < 200) break;
        }
        if (!found) throw error;
        // An account someone made before HR did could carry their own 2-step code: never take it over.
        const { data: f, error: fe } = await admin.auth.admin.mfa.listFactors({ userId: found.id });
        if (fe) throw fe;
        if ((f?.factors ?? []).length) {
          return reply({ error: 'An account with this email already exists and has its own 2-step code. Ask the owner to check it before giving a password.' }, 409);
        }
        const { error: ue } = await admin.auth.admin.updateUserById(found.id, { email_confirm: true, password, user_metadata: meta });
        if (ue) throw ue;
        userId = found.id;
      } else if (error) throw error;
      else userId = data.user.id;
      const { error: le } = await admin.from('people').update({ user_id: userId }).eq('id', p.id).is('user_id', null);
      if (le) throw le;
    }
    // Whoever was signed in with the old password is signed out everywhere.
    const { error: se } = await admin.rpc('end_sessions', { uid: userId });
    if (se) console.error('could not end old sessions', se);
    console.log('manager sign-in set', { person: p.id, by: caller.person_id });
    return reply({ email: p.email, temp_password: password });
  } catch (e) {
    console.error('create-manager-login failed', e);
    return reply({ error: 'This did not work. Try again in a minute.' }, 500);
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
