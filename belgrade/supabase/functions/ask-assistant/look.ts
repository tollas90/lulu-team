// What Izi can look up. Each one is a call the app's own pages make, with the session of the person who asks.
export class Say extends Error { say: string; constructor(m: string) { super(m); this.say = m; } }
type Ctx = { db: any; restaurants: { id: string; name: string }[]; hide: (t: string) => string };
const day = (x: unknown, what: string) => { if (typeof x !== 'string' || !/^20\d\d-\d\d-\d\d$/.test(x) || isNaN(Date.parse(x))) throw new Say(`Give ${what} as YYYY-MM-DD.`); return x; };
const span = (a: string, b: string) => Math.round((Date.parse(b) - Date.parse(a)) / 864e5) + 1;
const n0 = (x: unknown) => (x == null ? null : Math.round(Number(x)));
const n1 = (x: unknown) => (x == null ? null : Math.round(Number(x) * 10) / 10);
const flat = (x: unknown) => String(x ?? '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().trim();

export function lookups({ db, restaurants, hide }: Ctx) {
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
  };
  return (name: string, args: any) => { if (!Object.hasOwn(L, name)) throw new Say('There is no such tool.'); return L[name](args); };
}
