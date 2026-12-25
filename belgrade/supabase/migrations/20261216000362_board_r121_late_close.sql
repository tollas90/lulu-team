-- Round 121: a day closed after the 8:30 morning brief with a cash, card or payment difference is told to the owners, not only from two days late.

CREATE OR REPLACE FUNCTION app.closed_day_told()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare rn text; who text; d text; tol numeric := (select coalesce(max(g.cash_tolerance), 300) from public.group_settings g); why text;
begin
  if new.closed_all_day and (tg_op = 'INSERT' or not old.closed_all_day) then perform app.notify_closed_day(new, 'set'); end if;
  if tg_op = 'INSERT' and not new.closed_all_day and auth.uid() is not null and (new.business_date < app.business_day() - 7
     -- rounds 120 and 121: owners look at 8:30, with the morning brief, so a difference entered after that is told (without one, only after a week)
     or new.business_date < (now() at time zone 'Europe/Belgrade' - interval '8 hours 30 minutes')::date and greatest(abs(coalesce(new.cash_diff, 0)), abs(coalesce(new.card_diff, 0)), abs(coalesce(new.pay_gap, 0))) > tol) and not app.owns(new.restaurant_id) then
    select name into rn from public.restaurants where id = new.restaurant_id;
    who := coalesce((select full_name from public.people where id = app.me()), '?'); d := to_char(new.business_date, 'DD.MM.YYYY');
    why := coalesce(nullif(concat_ws('; ', nullif(trim(new.late_reason), ''), nullif(trim(new.diff_reason), ''), nullif(trim(new.card_diff_reason), ''), nullif(trim(new.pay_gap_reason), '')), ''), '-');
    perform app.tell_owners('late_close', new.id::text, 'A day was closed late',
      format('%s, %s: entered by %s. Sales %s RSD, cash counted %s RSD, cash difference %s RSD, cards %s RSD, payments vs sales %s RSD. Reason: %s', rn, d, who,
             round(coalesce(new.net_sales, 0)), round(coalesce(new.cash_counted, 0)), round(coalesce(new.cash_diff, 0)), round(coalesce(new.card_diff, 0)), round(coalesce(new.pay_gap, 0)), why),
      'Dan je zatvoren naknadno',
      format('%s, %s: uneo/la %s. Promet %s RSD, prebrojano %s RSD, razlika u kešu %s RSD, kartice %s RSD, plaćanja prema prometu %s RSD. Razlog: %s', rn, d, who,
             round(coalesce(new.net_sales, 0)), round(coalesce(new.cash_counted, 0)), round(coalesce(new.cash_diff, 0)), round(coalesce(new.card_diff, 0)), round(coalesce(new.pay_gap, 0)), why),
      '#/end?r=' || new.restaurant_id || '&d=' || new.business_date);
  end if;
  return null;
end $function$;
