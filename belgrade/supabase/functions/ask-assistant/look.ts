// What Izi can look up. Each one is a call the app's own pages make, with the session of the person who asks.
export class Say extends Error { say: string; constructor(m: string) { super(m); this.say = m; } }
// What the app itself shows this person as waiting (web/app.js iziNow): already without names of papers, reasons or notes.
export type Waits = { missing: boolean; items: { who: 'you' | 'managers'; when: string; what: string; more?: string; restaurant?: string; times?: number; days?: number; overdue?: boolean; link?: string }[] } | null;
type Ctx = { db: any; restaurants: { id: string; name: string }[]; hide: (t: string) => string; now?: Waits };
const day = (x: unknown, what: string) => { if (typeof x !== 'string' || !/^20\d\d-\d\d-\d\d$/.test(x) || isNaN(Date.parse(x))) throw new Say(`Give ${what} as YYYY-MM-DD.`); return x; };
const span = (a: string, b: string) => Math.round((Date.parse(b) - Date.parse(a)) / 864e5) + 1;
const n0 = (x: unknown) => (x == null ? null : Math.round(Number(x)));
const n1 = (x: unknown) => (x == null ? null : Math.round(Number(x) * 10) / 10);
const flat = (x: unknown) => String(x ?? '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().trim();

const plus = (d: string, n: number) => new Date(Date.parse(d) + n * 864e5).toISOString().slice(0, 10);
const total = (l: any[], k: string) => (l.some((x) => x[k] != null) ? l.reduce((s, x) => s + Number(x[k] ?? 0), 0) : null);
const words = (x: unknown, max: number) => String(x ?? '').replace(/\s+/g, ' ').trim().slice(0, max);

export function lookups({ db, restaurants, hide, now = null }: Ctx) {
  const rpc = async (name: string, args?: any) => {
    const { data, error } = await db.rpc(name, args);
    if (error) { if (error.code === '42501') throw new Say('This person has no access to this.'); console.error('look', name, error.code); throw new Error(name); }
    return data;
  };
  const place = (x: unknown) => {
    if (x == null || !flat(x) || /^(all|svi|sve)\b/.test(flat(x))) return null;
    const hit = restaurants.filter((r) => flat(r.name).includes(flat(x)) || flat(x).includes(flat(r.name).split(/[ ,]/)[0]));
    if (hit.length !== 1) throw new Say(`No such restaurant for this person. There are: ${restaurants.map((r) => r.name).join('; ') || 'none'}.`);
    return hit[0];
  };
  const L: Record<string, (a: any) => Promise<unknown>> = {
    async list_procedures() {
      const l = (await rpc('sop_list'))?.sops ?? [];
      return { procedures: l.slice(0, 300).map((s: any) => ({ id: s.id, title: hide(s.title || ''), title_sr: hide(s.title_sr || ''), for: s.dept, restaurants: s.restaurants, ...(s.status === 'published' ? {} : { status: s.status }) })) };
    },
    async read_procedure(a) {
      if (!/^[0-9a-f-]{36}$/.test(String(a?.id))) throw new Say('Use an id from list_procedures.');
      const d = await rpc('sop_get', { p_id: a.id }), s = d?.sop ?? d;
      if (!s?.title) throw new Say('This procedure is no longer there.');
      const steps = (s.steps ?? []).map((x: any, i: number) => ({ n: i + 1, en: hide(String(x.en ?? '').slice(0, 2000)), sr: hide(String(x.sr ?? '').slice(0, 2000)), ...(x.critical ? { critical: true } : {}) }));
      return { title: hide(s.title), link: `#/academy/sop?id=${a.id}`, ...(s.status && s.status !== 'published' ? { status: s.status } : {}), ...(s.pdf_path || s.pdf ? { also: 'It has a PDF you cannot read here.' } : {}), steps };
    },
    async figures(a) {
      const f = day(a?.from, 'from'), t = day(a?.to, 'to'), n = span(f, t), r = place(a?.restaurant);
      if (n < 1 || n > 100) throw new Say('Ask for 1 to 100 days at once.');
      const rows = (await rpc('report', { d_from: f, d_to: t, only_rid: r?.id ?? null })) ?? [];
      if (!rows.length) return { note: 'Nothing this person may see in this period.' };
      const by = new Map<string, any[]>(); for (const x of rows) by.set(x.restaurant, [...(by.get(x.restaurant) ?? []), x]);
      const sum = (l: any[], k: string) => (l.some((x) => x[k] != null) ? l.reduce((s, x) => s + Number(x[k] ?? 0), 0) : null);
      return { from: f, to: t, money: 'RSD, without VAT', restaurants: [...by].map(([name, l]) => {
        const c = l.filter((x) => x.closed && !x.closed_all_day), s = sum(c, 'net_sales'), g = sum(c, 'covers'), cost = sum(c, 'labour_cost');
        const waiting = l.filter((x) => !x.closed && !x.closed_all_day).map((x) => x.business_date);
        return { name, days_entered: c.length, ...(waiting.length ? { days_not_entered: waiting.slice(0, 40) } : {}), ...(l.some((x) => x.closed_all_day) ? { closed_all_day: l.filter((x) => x.closed_all_day).map((x) => x.business_date) } : {}),
          net_sales: n0(s), guests: n0(g), average_spend: s && g ? n0(s / g) : null, labour_cost: n0(cost), labour_percent: s && cost != null ? n1((cost / s) * 100) : null, labour_target_percent: n1(l.at(-1)?.labour_target), hours: n1(sum(c, 'hours')),
          budget_for_the_entered_days: n0(sum(c, 'budget_sales')), last_year_same_days: n0(sum(c, 'ly_sales')),
          ...(n <= 14 ? { days: c.map((x) => ({ date: x.business_date, net_sales: n0(x.net_sales), guests: x.covers, labour_percent: n1(x.labour_pct) })) } : {}) };
      }) };
    },
    async rota(a) {
      const d = day(a?.day, 'day'), r = place(a?.restaurant), list = r ? [r] : restaurants;
      return { restaurants: await Promise.all(list.map(async (p) => {
        const rows = ((await rpc('team_rota', { rid: p.id, week: d })) ?? []).filter((x: any) => !a?.only_that_day || x.work_date === d);
        const days: Record<string, Record<string, string[]>> = {};
        for (const x of rows) ((days[x.work_date] ??= {})[x.department || 'Other'] ??= []).push(`${hide(x.full_name)} ${String(x.start_at).slice(11, 16)}-${String(x.end_at).slice(11, 16)}${x.job_title ? ` (${x.job_title})` : ''}`);
        return { name: p.name, ...(rows.length ? { days } : { note: 'No published shifts here for these days, or this person may not see them.' }) };
      })) };
    },
    async open_repairs(a) {
      const r = place(a?.restaurant), l = ((await rpc('issues_list'))?.issues ?? []).filter((x: any) => x.kind === 'maintenance' && x.status !== 'done' && !x.closed_at && (!r || x.restaurant === r.name));
      return { open: l.length, page: '#/issues', repairs: l.slice(0, 60).map((x: any) => ({ restaurant: x.restaurant, what: hide(x.title || ''), details: hide(String(x.detail ?? '').slice(0, 300)), urgent: !!x.urgent, since: String(x.created_at).slice(0, 10) })) };
    },
    async audits(a) {
      const f = day(a?.from, 'from'), t = day(a?.to, 'to'); if (span(f, t) < 1 || span(f, t) > 400) throw new Say('Ask for at most 400 days.');
      const l = (await rpc('audit_scores', { d_from: f, d_to: t })) ?? [], name = new Map(restaurants.map((r) => [r.id, r.name]));
      return { from: f, to: t, audits: l.map((x: any) => ({ restaurant: name.get(x.restaurant_id) ?? '?', audit: x.title, times: x.audits, average: n1(x.avg_score), last: n1(x.last_score), last_on: String(x.last_at).slice(0, 10), by: x.self_check ? 'the restaurant itself' : 'independent', critical_fails: x.crit_fails })) };
    },
    // The list of the Tasks page as the app built it, with the tasks and open incidents the database knows of.
    async what_waits() {
      const soft = (n: string) => rpc(n).catch(() => null);
      const [mine, gave, owner, iss, own] = await Promise.all([soft('my_tasks'), soft('tasks_i_gave'), soft('owner_tasks'), soft('issues_list'), soft('owner_incidents')]);
      const task = (x: any) => ({ task: hide(words(x.title, 160)), ...(x.title_sr ? { task_sr: hide(words(x.title_sr, 160)) } : {}), restaurant: x.restaurant ?? undefined, with: hide(x.holder || x.owner || ''), ...(x.due_now ? { due: 'now' } : x.due_on ? { due: `${x.due_on}${x.due_time ? ` ${x.due_time}` : ''}` } : {}), ...(x.status === 'stuck' ? { stuck: true } : x.status === 'waiting_check' ? { waiting_for_a_check: true } : {}) });
      const l = (x: any) => (Array.isArray(x) ? x : []);
      const plain = l(mine).filter((x: any) => x.status !== 'done' && !x.key), have = new Set(plain.map((x: any) => x.id));
      const others = [...l(owner), ...l(gave)].filter((x: any) => x.status !== 'done' && !have.has(x.id) && have.add(x.id));
      // Incidents: only how many, where, what kind and since when. What happened stays on the page.
      const inc = new Map<string, any>(); for (const x of [...l(own), ...l(iss?.issues).filter((i: any) => i.kind === 'incident' && i.status === 'open')]) if (!inc.has(x.id)) inc.set(x.id, { restaurant: x.restaurant, kind: x.category, urgent: !!x.urgent, since: String(x.created_at).slice(0, 10) });
      const missing = [now ? '' : 'the list of the Tasks page', mine ? '' : 'their own tasks', iss ? '' : 'incidents'].filter(Boolean);
      return {
        ...(missing.length || now?.missing ? { could_not_load: missing.length ? missing : ['a part of the list'] } : {}),
        waiting_for_this_person: (now?.items ?? []).filter((x) => x.who === 'you').map(({ who: _, ...x }) => x),
        with_the_managers_inside_their_deadline: (now?.items ?? []).filter((x) => x.who === 'managers').map(({ who: _, ...x }) => x),
        their_tasks: plain.slice(0, 40).map(task), tasks_given_or_needing_owners: others.slice(0, 40).map(task),
        open_incidents: [...inc.values()].slice(0, 40), pages: { list: '#/tasks', incidents: '#/issues' },
      };
    },
    // One restaurant, one period, next to what is usual there: the same weekdays of the four weeks before.
    async explain(a) {
      const f = day(a?.from, 'from'), t = day(a?.to, 'to'), n = span(f, t), r = place(a?.restaurant) ?? (restaurants.length === 1 ? restaurants[0] : null);
      if (!r) throw new Say('Name one restaurant, and call this again for the next one.');
      if (n < 1 || n > 31) throw new Say('Ask for 1 to 31 days at once.');
      const b0 = plus(f, -28), b1 = plus(f, -1), wd = (d: string) => new Date(d + 'T12:00:00Z').getUTCDay(), soft = (p: any) => Promise.resolve(p).catch(() => null);
      const mondays: string[] = []; for (let d = plus(f, -((wd(f) + 6) % 7)); d <= t; d = plus(d, 7)) mondays.push(d);
      const [rows, dep, ...rest] = await Promise.all([rpc('report', { d_from: b0, d_to: t, only_rid: r.id }), soft(rpc('labour_by_department', { d_from: f, d_to: t, only_rids: [r.id] })),
        soft(Promise.all(n <= 7 ? [1, 2, 3, 4].map((k) => rpc('labour_by_department', { d_from: plus(f, -7 * k), d_to: plus(t, -7 * k), only_rids: [r.id] })) : [rpc('labour_by_department', { d_from: b0, d_to: b1, only_rids: [r.id] })])),
        n <= 14 ? soft(Promise.all(mondays.map((w) => rpc('team_rota', { rid: r.id, week: w })))) : null,
        soft(db.from('daily_closes').select('business_date, note_service, note_kitchen, note_maintenance').eq('restaurant_id', r.id).gte('business_date', f).lte('business_date', t).then((x: any) => (x.error ? null : x.data))),
        soft(rpc('delivery_list', { p_rid: r.id, p_from: f, p_to: t })), soft(rpc('issues_list')),
        soft(db.from('public_holidays').select('day, name').gte('day', b0).lte('day', t).then((x: any) => (x.error ? null : x.data)))]) as any[];
      const [before, rota, notes, dels, iss, hol] = rest;
      const good = (x: any) => x.closed && !x.closed_all_day, all = rows ?? [], cur = all.filter((x: any) => x.business_date >= f), old = all.filter((x: any) => x.business_date < f && good(x));
      const usual = (d: string, k: string) => { const l = old.filter((x: any) => wd(x.business_date) === wd(d) && x[k] != null); return l.length ? l.reduce((s: number, x: any) => s + Number(x[k]), 0) / l.length : null; };
      const days = cur.filter(good), out: any = { restaurant: r.name, from: f, to: t, usual_means: 'the average of the same weekdays in the four weeks before this period', money: 'RSD, without VAT' };
      if (!all.length) out.note = 'This person has no access to the sales here, or nothing is entered.';
      else {
        // only days that have a usual to stand next to, so the two sides cover the same days
        const pair = days.filter((x: any) => usual(x.business_date, 'net_sales') != null), add = (k: string) => { const v = pair.map((x: any) => usual(x.business_date, k)).filter((x: any) => x != null) as number[]; return v.length ? v.reduce((s, x) => s + x, 0) : null; };
        const S = total(pair, 'net_sales'), G = total(pair, 'covers'), C = total(pair, 'labour_cost'), H = total(pair, 'hours'), S0 = add('net_sales'), G0 = add('covers'), C0 = add('labour_cost'), H0 = add('hours');
        out.days_entered = days.length; out.not_entered = cur.filter((x: any) => !x.closed && !x.closed_all_day).map((x: any) => x.business_date); out.closed_all_day = cur.filter((x: any) => x.closed_all_day).map((x: any) => x.business_date);
        out.this_period = { net_sales: n0(S), guests: n0(G), average_spend: S && G ? n0(S / G) : null, hours: n1(H), labour_cost: n0(C), labour_percent: S && C != null ? n1((C / S) * 100) : null, sales_per_hour: S && H ? n0(S / H) : null };
        out.usual = { net_sales: n0(S0), guests: n0(G0), average_spend: S0 && G0 ? n0(S0 / G0) : null, hours: n1(H0), labour_cost: n0(C0), labour_percent: S0 && C0 != null ? n1((C0 / S0) * 100) : null, sales_per_hour: S0 && H0 ? n0(S0 / H0) : null };
        out.labour_target_percent = n1(cur.at(-1)?.labour_target);
        if (S && G && S0 && G0) out.why_sales_moved = { difference: n0(S - S0), from_number_of_guests: n0((G - G0) * (S0 / G0)), from_spend_per_guest: n0(G * (S / G - S0 / G0)) };
        if (S && C != null && S0 && C0 != null) out.why_labour_percent_moved = { points: n1((C / S - C0 / S0) * 100), from_sales_points: n1((C0 / S - C0 / S0) * 100), from_labour_cost_points: n1(((C - C0) / S) * 100) };
        out.budget_same_days = n0(total(days, 'budget_sales')); out.last_year_same_days = n0(total(days, 'ly_sales'));
        const side = (l: any[]) => ({ cash_difference: n0(total(l, 'cash_diff')), voids_and_free_items: n0(total(l, 'voids_comps')), discounts: n0(total(l, 'discounts')) });
        out.till = { this_period: side(days), usual_for_as_many_days: Object.fromEntries(Object.entries(side(old)).map(([k, v]) => [k, v == null || !old.length ? null : n0((v / old.length) * days.length)])) };
        if (days.some((x: any) => Number(x.unconfirmed_hours) > 0)) out.hours_not_confirmed_yet = n1(total(days, 'unconfirmed_hours'));
        const one = (x: any) => ({ date: x.business_date, weekday: new Date(x.business_date + 'T12:00:00Z').toLocaleDateString('en-GB', { weekday: 'long', timeZone: 'UTC' }), net_sales: n0(x.net_sales), usual_sales: n0(usual(x.business_date, 'net_sales')), guests: x.covers, usual_guests: n0(usual(x.business_date, 'covers')), hours: n1(x.hours), usual_hours: n1(usual(x.business_date, 'hours')), labour_percent: n1(x.labour_pct) });
        const off = (x: any) => Math.abs(Number(x.net_sales) - (usual(x.business_date, 'net_sales') ?? Number(x.net_sales)));
        if (n <= 14) out.days = days.map(one); else out.days_furthest_from_usual = [...days].sort((x: any, y: any) => off(y) - off(x)).slice(0, 7).map(one);
      }
      // Hours only: the cost of one department could give away one person's pay.
      if (dep?.length) {
        const m = new Map<string, any>(), get = (k: string) => { if (!m.has(k)) m.set(k, { hours: 0, before: 0, planned: 0 }); return m.get(k); };
        const sum = (x: any) => Number(x.hours ?? 0) + Number(x.unconfirmed_hours ?? 0);
        for (const x of dep) if (x.department !== 'Other labour costs') get(x.department).hours += sum(x);
        for (const l of before ?? []) for (const x of l) if (x.department !== 'Other labour costs') get(x.department).before += sum(x) * (n <= 7 ? 1 / 4 : n / 28);
        for (const x of (rota ?? []).flat()) if (x.work_date >= f && x.work_date <= t) get(x.department || 'No department').planned += (Date.parse(x.end_at) - Date.parse(x.start_at)) / 36e5;
        if (rota) out.planned_note = 'Planned hours are shift lengths with breaks inside; a small gap to the worked hours is normal.';
        out.hours_by_department = [...m].filter(([, x]) => x.hours || x.before || x.planned).map(([k, x]) => ({ department: k, hours: n1(x.hours), ...(before ? { usual: n1(x.before) } : {}), ...(rota ? { planned_on_the_rota: n1(x.planned) } : {}) }));
      }
      const said = (notes ?? []).map((x: any) => ({ date: x.business_date, ...Object.fromEntries([['service', x.note_service], ['kitchen', x.note_kitchen], ['repairs', x.note_maintenance]].filter(([, v]) => words(v, 1)).map(([k, v]) => [k, hide(words(v, 260))])) })).filter((x: any) => Object.keys(x).length > 1);
      if (said.length) out.notes_from_end_of_day = said;
      const refused = (dels ?? []).filter((x: any) => x.refused && !x.removed); if (refused.length) out.refused_deliveries = refused.slice(0, 20).map((x: any) => ({ date: x.business_date, supplier: hide(words(x.supplier, 80)) }));
      const broken = (iss?.issues ?? []).filter((x: any) => x.kind === 'maintenance' && x.restaurant === r.name && String(x.created_at).slice(0, 10) <= t && (x.status === 'open' || String(x.closed_at ?? '').slice(0, 10) >= f));
      if (broken.length) out.repairs_open_in_the_period = broken.slice(0, 15).map((x: any) => ({ what: hide(words(x.title, 120)), since: String(x.created_at).slice(0, 10), urgent: !!x.urgent }));
      const H1 = (hol ?? []).filter((x: any) => x.day >= f), H2 = (hol ?? []).filter((x: any) => x.day < f);
      if (H1.length) out.public_holidays = H1; if (H2.length) out.public_holidays_in_the_weeks_before = H2;
      out.pages = { sales: '#/cc', labour: '#/cc/labour', cash: '#/cc/cash', one_day: `#/end?r=${r.id}&d=${days.length === 1 ? days[0].business_date : t}`, rota: '#/rota' };
      return out;
    },
    async deliveries(a) {
      const f = day(a?.from, 'from'), t = day(a?.to, 'to'), r = place(a?.restaurant), list = r ? [r] : restaurants; if (span(f, t) < 1 || span(f, t) > 100) throw new Say('Ask for 1 to 100 days at once.');
      return { from: f, to: t, note: 'The app holds what was received and its temperature, not prices, quantities or stock.', restaurants: await Promise.all(list.map(async (p) => {
        const l = ((await rpc('delivery_list', { p_rid: p.id, p_from: f, p_to: t })) ?? []).filter((x: any) => !x.removed), no = l.filter((x: any) => x.refused);
        return { name: p.name, received: l.length - no.length, refused: no.slice(0, 20).map((x: any) => ({ date: x.business_date, supplier: hide(words(x.supplier, 80)) })), latest: l.slice(-12).map((x: any) => ({ date: x.business_date, time: x.at_time, supplier: hide(words(x.supplier, 80)), temperature: x.temp, allowed: [x.min_temp, x.max_temp], ...(x.refused ? { refused: true } : {}) })) };
      })) };
    },
  };
  return (name: string, args: any) => { if (!Object.hasOwn(L, name)) throw new Say('There is no such tool.'); return L[name](args); };
}
