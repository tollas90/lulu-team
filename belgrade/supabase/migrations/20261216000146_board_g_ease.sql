-- Fresh board, package G (17 Dec): easier for staff and GMs.
-- G1 swaps need the manager (decision 8): the colleague agreeing no longer moves the shift. The managers are told,
--    approving moves it (app.apply_swap, unchanged), and the colleague hears when it is theirs.
-- G2 copy_shifts(rows): "Copy last week" copies what it can and names what it skipped and why.
-- G3 borrow from another restaurant: cover_elsewhere(open shift) lists free people at the other restaurants of the
--    group; ask_borrow sends a one-tap ask to their GM; answer_borrow(yes) lends them for that day and fills the shift.
-- G4 audit checklists in both languages: label = English, label_sr = the Serbian wording, section_en for headings;
--    fixes keep both labels.
begin;

do $guard$ declare newer boolean := false; begin
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    execute 'select exists (select 1 from supabase_migrations.schema_migrations where version > ''20261216000146'')' into newer;
  end if;
  if newer then
    raise exception 'Migration 20261216000146 is older than one already applied: running it again would undo later fixes';
  end if;
end $guard$;

-- G1 ------------------------------------------------------------------------------------------------------------
create or replace function public.agree_swap(req uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; who text; mate text;
begin
  update public.requests set swap_agreed_at = now()
   where id = req and kind = 'swap' and swap_person_id = app.me() and status = 'pending' and swap_agreed_at is null
  returning * into r;
  if r is null then raise exception 'This swap is not waiting for you' using errcode = '42501'; end if;
  select full_name into who from public.people where id = r.person_id;
  select full_name into mate from public.people where id = r.swap_person_id;
  -- the managers decide (decision 8); the person who asked hears that the colleague said yes
  perform app.notify(r.person_id, 'swap_agreed', r.id::text, 'Swap: colleague agreed',
    format('%s agreed to take your shift on %s. Your manager approves it next.', mate, app.day_en(r.start_date)),
    'Zamena: kolega je pristao',
    format('%s je pristao/la da preuzme tvoju smenu %s. Sledeće je odobrava menadžer.', mate, app.day_sr(r.start_date)), '#/leave');
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'swap_approve', r.id::text, 'Swap to approve',
         format('%s gives their shift on %s to %s. Approve it to change the rota.', who, app.day_en(r.start_date), mate),
         'Zamena za odobrenje',
         format('%s daje smenu %s osobi %s. Odobri da bi se raspored promenio.', who, app.day_sr(r.start_date), mate),
         '#/requests'
    from public.role_assignments ra
   where ra.restaurant_id = r.restaurant_id and ra.role in ('gm', 'manager') and app.role_live(ra)
     and ra.person_id not in (r.person_id, r.swap_person_id)
  on conflict do nothing;
end $$;
revoke all on function public.agree_swap(uuid) from public, anon;
grant execute on function public.agree_swap(uuid) to authenticated;

-- the colleague hears that the shift is now theirs
create or replace function app.notify_swap_done() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare who text;
begin
  if new.kind = 'swap' and new.status = 'approved' and old.status is distinct from 'approved' then
    select full_name into who from public.people where id = new.person_id;
    perform app.notify(new.swap_person_id, 'swap_done', new.id::text, 'Shift is yours',
      format('Your manager approved the swap: you work %s''s shift on %s.', who, app.day_en(new.start_date)),
      'Smena je tvoja',
      format('Menadžer je odobrio zamenu: radiš smenu osobe %s %s.', who, app.day_sr(new.start_date)), '#/');
  end if;
  return null;
end $$;
revoke all on function app.notify_swap_done() from public, anon, authenticated;
drop trigger if exists zz_notify_swap_done on public.requests;
create trigger zz_notify_swap_done after update of status on public.requests
  for each row execute function app.notify_swap_done();

-- G2 ------------------------------------------------------------------------------------------------------------
create or replace function public.copy_shifts(rows jsonb)
returns table (added integer, skipped jsonb)
language plpgsql security invoker set search_path = public, pg_temp as $$
declare r jsonb; n int := 0; sk jsonb := '[]'::jsonb; nm text;
begin
  if jsonb_typeof(rows) <> 'array' or jsonb_array_length(rows) > 500 then raise exception 'Copy up to 500 shifts at a time' using errcode = '22023'; end if;
  for r in select * from jsonb_array_elements(rows) loop
    begin
      insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, note, job_title)
      values ((r ->> 'restaurant_id')::uuid, (r ->> 'person_id')::uuid, nullif(r ->> 'department_id', '')::uuid, (r ->> 'work_date')::date,
              coalesce(r ->> 'kind', 'work'), (r ->> 'start_at')::timestamp, (r ->> 'end_at')::timestamp,
              coalesce((r ->> 'break_min')::int, 0), r ->> 'note', r ->> 'job_title');
      n := n + 1;
    exception when others then
      select full_name into nm from public.people where id = (r ->> 'person_id')::uuid;
      sk := sk || jsonb_build_object('person_id', r ->> 'person_id', 'person', coalesce(nm, ''), 'date', r ->> 'work_date',
                                     'why', case when sqlstate = '42501' and sqlerrm like '%row-level security%' then 'You cannot plan this person here' else sqlerrm end);
    end;
  end loop;
  return query select n, sk;
end $$;
revoke all on function public.copy_shifts(jsonb) from public, anon;
grant execute on function public.copy_shifts(jsonb) to authenticated;

-- G3 ------------------------------------------------------------------------------------------------------------
create table if not exists public.borrow_asks (
  id uuid primary key default gen_random_uuid(),
  open_shift_id uuid not null references public.open_shifts(id) on delete cascade,
  person_id uuid not null references public.people(id),
  from_restaurant uuid not null references public.restaurants(id),
  to_restaurant uuid not null references public.restaurants(id),
  asked_by uuid not null references public.people(id),
  asked_at timestamptz not null default now(),
  note text check (note is null or length(note) <= 300),
  answer text check (answer in ('yes', 'no', 'gone')),
  answer_note text check (answer_note is null or length(answer_note) <= 300),
  answered_by uuid references public.people(id),
  answered_at timestamptz
);
create unique index if not exists borrow_asks_one_open on public.borrow_asks (open_shift_id, person_id) where answer is null;
create index if not exists borrow_asks_from on public.borrow_asks (from_restaurant) where answer is null;
alter table public.borrow_asks enable row level security;
alter table public.borrow_asks force row level security;
revoke all on public.borrow_asks from anon, authenticated;
grant select on public.borrow_asks to authenticated;
drop policy if exists borrow_asks_read on public.borrow_asks;
create policy borrow_asks_read on public.borrow_asks for select to authenticated
  using (app.can(to_restaurant, 'rota_edit', 1) or app.my_rank(from_restaurant) >= app.role_rank('gm') or person_id = app.me());

-- free people at the other restaurants of the group for one open shift
create or replace function public.cover_elsewhere(oid uuid)
returns table (person_id uuid, full_name text, home_id uuid, home text, department text, job_title text, same_department boolean,
               blocked text, asked boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  with o as (select os.*, (select d.name from public.departments d where d.id = os.department_id) as dname
               from public.open_shifts os
              where os.id = oid and os.filled_at is null and app.rota_edit_ok(os.restaurant_id, os.department_id))
  select p.id, p.full_name, h.id, h.name, d.name, p.job_title, d.name is not distinct from o.dname,
         app.starter_block(p.id),
         exists (select 1 from public.borrow_asks b where b.open_shift_id = o.id and b.person_id = p.id and b.answer is null)
  from o
  join public.restaurants here on here.id = o.restaurant_id
  join public.people p on p.restaurant_id <> o.restaurant_id
  join public.restaurants h on h.id = p.restaurant_id and h.kind = 'restaurant'
  left join public.departments d on d.id = p.department_id
  where here.kind = 'restaurant' and not p.off_rota and not p.is_system and p.id is distinct from o.from_person
    and (p.end_date is null or p.end_date >= o.work_date) and (p.start_date is null or p.start_date <= o.work_date)
    and not app.works_at(p.id, o.restaurant_id)
    and not exists (select 1 from public.shifts s where s.person_id = p.id and s.kind = 'work'
                      and s.start_at < o.end_at + interval '11 hours' and s.end_at > o.start_at - interval '11 hours')
    and not exists (select 1 from public.requests q where q.person_id = p.id and q.status = 'approved' and q.kind <> 'swap'
                      and o.work_date between q.start_date and q.end_date)
  order by 7 desc, 8 nulls first, 4, 2
  limit 40
$$;
revoke all on function public.cover_elsewhere(uuid) from public, anon;
grant execute on function public.cover_elsewhere(uuid) to authenticated;

create or replace function public.ask_borrow(oid uuid, pid uuid, p_note text default null)
returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare o record; p record; aid uuid; here text; asker text;
begin
  select * into o from public.open_shifts where id = oid and filled_at is null;
  if o is null then raise exception 'This shift has already been covered' using errcode = '23505'; end if;
  if not app.rota_edit_ok(o.restaurant_id, o.department_id) then raise exception 'Managers only' using errcode = '42501'; end if;
  if not exists (select 1 from public.cover_elsewhere(oid) c where c.person_id = pid) then
    raise exception 'This person is not free for this shift' using errcode = '23514';
  end if;
  select * into p from public.people where id = pid;
  insert into public.borrow_asks (open_shift_id, person_id, from_restaurant, to_restaurant, asked_by, note)
  values (oid, pid, p.restaurant_id, o.restaurant_id, app.me(), nullif(trim(coalesce(p_note, '')), ''))
  on conflict (open_shift_id, person_id) where answer is null do nothing
  returning id into aid;
  if aid is null then raise exception 'You have already asked for this person' using errcode = '23505'; end if;
  select name into here from public.restaurants where id = o.restaurant_id;
  select full_name into asker from public.people where id = app.me();
  insert into public.notifications (person_id, kind, ref, title_en, body_en, title_sr, body_sr, url)
  select distinct ra.person_id, 'borrow_ask', aid::text, 'Cover asked',
         format('%s (%s) asks to borrow %s on %s, %s-%s.', asker, here, p.full_name, app.day_en(o.work_date),
                to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
         'Zahtev za ispomoć',
         format('%s (%s) traži da pozajmi osobu %s %s, %s-%s.', asker, here, p.full_name, app.day_sr(o.work_date),
                to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
         '#/borrow'
    from public.role_assignments ra
   where ra.restaurant_id = p.restaurant_id and ra.role = 'gm' and app.role_live(ra) and ra.person_id <> pid
  on conflict do nothing;
  return aid;
end $$;
revoke all on function public.ask_borrow(uuid, uuid, text) from public, anon;
grant execute on function public.ask_borrow(uuid, uuid, text) to authenticated;

create or replace function public.answer_borrow(aid uuid, yes boolean, why text default null)
returns text language plpgsql security definer set search_path = public, pg_temp as $$
declare b record; o record; p record; here text; sid uuid;
begin
  select * into b from public.borrow_asks where id = aid for update;
  if b is null or b.answer is not null then raise exception 'This ask has already been answered' using errcode = '23505'; end if;
  if app.my_rank(b.from_restaurant) < app.role_rank('gm') or b.person_id = app.me() then
    raise exception 'Only the GM of their restaurant can answer' using errcode = '42501';
  end if;
  select * into o from public.open_shifts where id = b.open_shift_id for update;
  select * into p from public.people where id = b.person_id;
  select name into here from public.restaurants where id = b.to_restaurant;
  if not yes then
    update public.borrow_asks set answer = 'no', answer_note = nullif(trim(coalesce(why, '')), ''), answered_by = app.me(), answered_at = now() where id = aid;
    perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: no',
      format('%s cannot come to %s on %s%s', p.full_name, here, app.day_en(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')),
      'Ispomoć: ne',
      format('%s ne može da dođe u %s %s%s', p.full_name, here, app.day_sr(o.work_date), coalesce(': ' || nullif(trim(why), ''), '.')), '#/');
    return 'no';
  end if;
  if o.filled_at is not null then
    update public.borrow_asks set answer = 'gone', answered_by = app.me(), answered_at = now() where id = aid;
    return 'gone';
  end if;
  if exists (select 1 from public.shifts s where s.person_id = b.person_id and s.kind = 'work' and s.start_at < o.end_at and s.end_at > o.start_at) then
    raise exception '% already has a shift at that time', p.full_name using errcode = '23505';
  end if;
  -- lent for that day only, the same way a GM lends a person on their page (app.can_lend)
  if not app.works_at(b.person_id, b.to_restaurant) then
    insert into public.role_assignments (person_id, role, restaurant_id, valid_from, valid_until)
    values (b.person_id, 'staff', b.to_restaurant, o.work_date, o.work_date);
  end if;
  insert into public.shifts (restaurant_id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title, note)
  values (o.restaurant_id, b.person_id, o.department_id, o.work_date, 'work', o.start_at, o.end_at, o.break_min, o.job_title, 'Cover')
  returning id into sid;
  update public.open_shifts set filled_by = b.person_id, filled_at = now() where id = o.id;
  update public.borrow_asks set answer = 'yes', answered_by = app.me(), answered_at = now() where id = aid;
  update public.borrow_asks set answer = 'gone', answered_at = now() where open_shift_id = o.id and answer is null;
  perform app.notify(b.asked_by, 'borrow_answer', aid::text, 'Cover: yes',
    format('%s comes to %s on %s, %s-%s. The shift is on your rota.', p.full_name, here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Ispomoć: da',
    format('%s dolazi u %s %s, %s-%s. Smena je u tvom rasporedu.', p.full_name, here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/rota');
  perform app.notify(b.person_id, 'shift', 'borrow:' || aid::text, 'Extra shift at ' || here,
    format('You work at %s on %s, %s-%s.', here, app.day_en(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')),
    'Dodatna smena: ' || here,
    format('Radiš u restoranu %s %s, %s-%s.', here, app.day_sr(o.work_date), to_char(o.start_at, 'HH24:MI'), to_char(o.end_at, 'HH24:MI')), '#/');
  return 'yes';
end $$;
revoke all on function public.answer_borrow(uuid, boolean, text) from public, anon;
grant execute on function public.answer_borrow(uuid, boolean, text) to authenticated;

-- asks waiting for me (GM of the person's restaurant), with what the shift is
create or replace function public.borrow_inbox()
returns table (id uuid, person_id uuid, full_name text, to_restaurant text, asked_by text, asked_at timestamptz, note text,
               work_date date, start_at timestamp, end_at timestamp, job_title text, still_open boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select b.id, b.person_id, p.full_name, r.name, a.full_name, b.asked_at, b.note, o.work_date, o.start_at, o.end_at, o.job_title, o.filled_at is null
    from public.borrow_asks b
    join public.open_shifts o on o.id = b.open_shift_id
    join public.people p on p.id = b.person_id
    join public.people a on a.id = b.asked_by
    join public.restaurants r on r.id = b.to_restaurant
   where b.answer is null and app.my_rank(b.from_restaurant) >= app.role_rank('gm') and b.person_id <> app.me()
     and o.work_date >= (now() at time zone 'Europe/Belgrade')::date
   order by o.work_date, o.start_at
$$;
revoke all on function public.borrow_inbox() from public, anon;
grant execute on function public.borrow_inbox() to authenticated;

-- G4 ------------------------------------------------------------------------------------------------------------
alter table public.audit_fixes add column if not exists label_sr text;
create or replace function app.audit_fix_label_sr() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.label_sr is null then
    select f ->> 'label_sr' into new.label_sr
      from public.form_entries e, jsonb_array_elements(e.fields) f
     where e.id = new.entry_id and f ->> 'id' = new.item_id limit 1;
  end if;
  return new;
end $$;
revoke all on function app.audit_fix_label_sr() from public, anon, authenticated;
drop trigger if exists audit_fix_label_sr on public.audit_fixes;
create trigger audit_fix_label_sr before insert on public.audit_fixes for each row execute function app.audit_fix_label_sr();

create temp table g_aud (id text primary key, en text) on commit drop;
insert into g_aud values
('b01','Work surfaces clean'),('b02','Fridges and coolers clean'),('b03','Bar dry store clean'),('b04','Dishwashing area clean'),('b05','Food stored tidily'),
('b06','Work utensils clean'),('b07','Work equipment clean'),('b08','Walls clean'),('b09','Floor clean'),('b10','Bottle shelves clean'),('b11','Ice machines'),
('b12','Side bar tidy'),('b13','Back-bar fridges clean'),('b14','Food safe to eat'),('b15','Use-by dates on original labels'),
('b16','Stickers on juices, fruit, toppings and similar'),('b17','No spoons left in food'),('b18','Food kept at the right temperature'),
('b19','Labels on cakes, sauces and toppings'),('b20','Labels on ice cream'),('b21','Hygiene checks done'),('b22','Temperature sheets'),
('b23','Pizza scissors kept tidily (waiters)'),('b24','Disinfectant solution in utensil buckets'),('b25','Cleaning chemicals used correctly'),
('b26','Bread baskets tidy (waiters)'),('b27','Cutlery kept tidily (waiters)'),('b28','Transport packaging (cardboard or wood)'),('b29','Bar cold room tidy'),
('b30','Goods on the floor'),
('k01','Work surfaces clean'),('k02','Fridges and coolers clean'),('k03','Fridge temperatures in order'),('k04','Pass clean: shelves and plates'),
('k05','Work utensils kept tidily'),('k06','Work utensils clean'),('k07','Work equipment clean'),('k08','Walls clean'),('k09','Floor clean'),
('k10','Ceiling clean (ventilation ducts)'),('k11','Stairs clean'),('k12','Dry store clean'),('k13','Chiller room clean'),('k14','Ante-room clean'),
('k15','Freezer room clean'),('k16','Butchery clean'),('k17','Changing room clean'),('k18','Staff toilets clean'),('k19','Fish display counter clean'),
('k20','Work uniform'),('k21','Ventilation system clean'),('k22','Bin room clean'),('k23','Chlorine sink used'),('k24','Rubbish bins'),
('k25','Fryer oil changed'),('k26','Cleaning equipment kept tidily'),('k27','Work hat'),('k28','Delivery notes in order'),('k29','Full label present'),
('k30','Use-by dates in order'),('k31','Delivered food in good order'),('k32','Transport packaging kept off work surfaces'),
('k33','Goods stored at the right temperature in time'),('k34','FIFO'),('k35','Fresh food frozen correctly'),('k36','Returns to supplier'),
('k37','Fruit and vegetables sorted'),('k38','Transport packaging (cardboard or wood)'),('k39','Right temperature range'),('k40','Correct use and use-by dates'),
('k41','"Out of use" mark'),('k42','Food stored tidily'),('k43','"Sample" mark'),('k44','Opened food in the dry store'),('k45','Goods on the floor'),
('k46','Leftovers and trimmings used in time'),('k47','Food in fridges checked'),('k48','Food moved into new clean containers'),('k49','Stickers present'),
('k50','In-house labels present'),('k51','Defrost dates'),('k52','Food safe to eat'),('k53','Containers and food covered'),
('k54','Containers stacked without protection between foods'),('k55','No spoons left in food'),('k56','Food protected in fridges with condensation'),
('k57','Eggs covered, cardboard packaging'),('k58','Chopping boards changed regularly'),('k59','Mats under chopping boards'),('k60','Cloths clean and tidy'),
('k61','Disinfectants used'),('k62','Cleaning chemicals used correctly'),('k63','Sauce boats, service boards and similar tidy'),('k64','Old stickers removed'),
('k65','Traceability checks'),('k66','Cold rooms clean'),('k67','Floor clean'),('k68','Shelves clean'),('k69','Use-by dates'),
('k70','Goods stored at the right temperature in time'),('k71','FIFO'),('k72','Original labels kept'),('k73','Temperature sheets'),('k74','Daily cleaning sheets'),
('k75','Deep cleaning sheets'),('k76','Write-off sheets'),('k77','Intervent (pest control)'),('k78','CIN'),('k79','Frost'),('k80','Silbo delivery notes'),
('k81','Write-off sheets and tables'),
('p01','Work surfaces clean'),('p02','Floor clean'),('p03','Work utensils clean'),('p04','Work utensils kept tidily'),('p05','Fridges and coolers clean'),
('p06','Fridge temperatures in order'),('p07','Cake containers clean'),('p08','Cleaning chemicals used correctly'),('p09','Rubbish bins'),('p10','Goods on the floor'),
('p11','Cakes of the right quality'),('p12','Ice cream of the right quality'),('p13','Cake use-by dates'),('p14','Ice cream use-by dates'),('p15','Cake labels'),
('p16','Labels on sauces, toppings and decorations'),('p17','Ice cream labels'),('p18','Use-by dates in order'),('p19','Delivered cakes in good order'),
('p20','Transport packaging kept off work surfaces'),('p21','Goods stored at the right temperature in time'),('p22','"Out of use" mark'),
('p23','Cakes in the fridge checked'),('p24','Ice cream in the freezers checked'),('p25','Food stored tidily'),('p26','Food safe to eat'),
('p27','No spoons left in food'),('p28','FIFO'),('p29','Delivery notes'),('p30','Temperature sheets'),('p31','Deep cleaning sheets'),('p32','Write-off sheets');
create temp table g_sec (sr text primary key, en text) on commit drop;
insert into g_sec values ('Dokumentacija','Paperwork'),('Dokumentacija administracija','Paperwork and admin'),('Donji magacin','Lower store'),
('Higijensko stanje','Hygiene'),('Kvalitet kolača','Cake quality'),('Prijem kolača i sladoleda','Receiving cakes and ice cream'),
('Prijem namirnica','Receiving food'),('Priprema pre početka rada','Preparation before service'),('Skladištenje namirnica','Food storage'),
('Urednost tokom rada','Tidiness during service'),('Urednost u toku rada','Tidiness during service'),('Šank','Bar');

-- templates and audits not yet finished get both languages; finished audits keep the wording they were done with
create temp table g_tgt on commit drop as
  select 'form_templates'::text tb, t.id::text tid, t.fields from public.form_templates t where t.kind = 'audit'
  union all
  select 'form_entries', e.id::text, e.fields from public.form_entries e join public.form_templates t on t.id = e.template_id
   where t.kind = 'audit' and e.status is distinct from 'done';
create temp table g_new on commit drop as
  select tb, tid, (select jsonb_agg(case
            when g.id is not null and coalesce(f ->> 'label_sr', '') = ''
              then f || jsonb_build_object('label', g.en, 'label_sr', f ->> 'label')
                     || coalesce((select jsonb_build_object('section_en', s.en) from g_sec s where s.sr = f ->> 'section'), '{}'::jsonb)
            else f end order by o)
          from jsonb_array_elements(x.fields) with ordinality y(f, o) left join g_aud g on g.id = f ->> 'id') as fields
    from g_tgt x;
update public.form_templates t set fields = n.fields from g_new n where n.tb = 'form_templates' and n.tid = t.id::text;
do $$ begin
  perform set_config('app.linking', 'on', true);
  update public.form_entries e set fields = n.fields from g_new n where n.tb = 'form_entries' and n.tid = e.id::text and e.fields is distinct from n.fields;
  perform set_config('app.linking', 'off', true);
end $$;
-- fixes already raised: keep the Serbian wording and add the English one
update public.audit_fixes x set label_sr = x.label, label = g.en from g_aud g where g.id = x.item_id and x.label_sr is null;

commit;
