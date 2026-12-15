// Sends waiting notices to the phones people have turned notifications on for (web push).
// Called every minute by the database (pg_cron + pg_net) while notices wait; the call carries a random token that
// only the database knows, checked with public.push_token_ok. Deploy with "Verify JWT" OFF.
// Secrets: VAPID_KEYS (JSON with publicKey and privateKey as JWK). SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY
// are given to every function by Supabase. Nothing here is sent to the browser except the notice itself.
import 'jsr:@supabase/functions-js/edge-runtime.d.ts';
import { createClient } from 'npm:@supabase/supabase-js@2';
import * as webpush from 'jsr:@negrel/webpush@0.5.0';

const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false, autoRefreshToken: false },
});

let server: webpush.ApplicationServer | null = null;
async function appServer() {
  if (!server) {
    const keys = await webpush.importVapidKeys(JSON.parse(Deno.env.get('VAPID_KEYS') ?? '{}'), { extractable: false });
    server = await webpush.ApplicationServer.new({ contactInformation: 'https://belgrade-backoffice.pages.dev', vapidKeys: keys });
  }
  return server;
}

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return new Response('Not found', { status: 404 });
  const token = req.headers.get('x-push-token') ?? '';
  const { data: ok, error: te } = await admin.rpc('push_token_ok', { t: token });
  if (te || ok !== true) return new Response('Forbidden', { status: 403 });

  const since = new Date(Date.now() - 24 * 3600 * 1000).toISOString();
  const { data: notes, error: ne } = await admin.from('notifications')
    .select('id, person_id, title_en, body_en, title_sr, body_sr, url')
    .eq('push_state', 'waiting').gte('created_at', since).order('created_at').limit(200);
  if (ne) { console.error('read notices', ne); return new Response('Error', { status: 500 }); }
  if (!notes?.length) return Response.json({ sent: 0 });

  const people = [...new Set(notes.map((n) => n.person_id))];
  const { data: subs, error: se } = await admin.from('push_subscriptions')
    .select('id, person_id, endpoint, p256dh, auth, lang').in('person_id', people);
  if (se) { console.error('read subscriptions', se); return new Response('Error', { status: 500 }); }

  const as = await appServer();
  let sent = 0;
  for (const n of notes) {
    const mine = (subs ?? []).filter((s) => s.person_id === n.person_id);
    let delivered = false;
    for (const s of mine) {
      const sr = s.lang === 'sr';
      const payload = JSON.stringify({ title: sr ? n.title_sr : n.title_en, body: sr ? n.body_sr : n.body_en, url: n.url, id: n.id });
      try {
        await as.subscribe({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } })
          .pushTextMessage(payload, { ttl: 6 * 3600, urgency: webpush.Urgency.Normal });
        delivered = true;
        await admin.from('push_subscriptions').update({ last_ok_at: new Date().toISOString() }).eq('id', s.id);
      } catch (e) {
        // A phone that unsubscribed or reinstalled answers 404 or 410: forget it.
        const gone = e instanceof webpush.PushMessageError && e.isGone();
        if (gone) await admin.from('push_subscriptions').delete().eq('id', s.id);
        else console.error('push failed', (e as Error)?.message);
      }
    }
    await admin.from('notifications')
      .update({ push_state: delivered ? 'sent' : (mine.length ? 'failed' : 'none'), pushed_at: new Date().toISOString() })
      .eq('id', n.id);
    if (delivered) sent++;
  }
  return Response.json({ sent });
});
