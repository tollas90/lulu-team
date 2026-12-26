-- Miya gets Bottega's kitchen audit (Zsolt, 26 Dec: "make one it should be the same"), the way "Copy to another restaurant" makes it.
-- Questions that do not exist at Miya are answered N/A or taken off on the audit templates page.
insert into public.form_templates (key, kind, title, title_sr, restaurant_id, fields)
select 'audit_kitchen_' || left(replace(r.id::text, '-', ''), 8), 'audit', t.title, t.title_sr, r.id,
       (select jsonb_agg(f - 'only' order by o) from jsonb_array_elements(t.fields) with ordinality x(f, o)
         where not coalesce((f ->> 'retired')::boolean, false) and coalesce(f ->> 'only', r.id::text) = r.id::text)
  from public.form_templates t, public.restaurants r
 where t.key = 'audit_kitchen' and t.active and r.code = 'MIYA-GAL' and r.kind = 'restaurant'
   and not exists (select 1 from public.form_templates x where x.kind = 'audit' and x.active and app.audit_base_key(x.key) = 'audit_kitchen' and (x.restaurant_id is null or x.restaurant_id = r.id))
on conflict (key) do nothing;
