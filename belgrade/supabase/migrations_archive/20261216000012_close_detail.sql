-- End of day in more detail: how guests paid, tips, a card terminal check and notes by area.
-- Everything new is optional or defaults to 0, so earlier closes stay valid.

alter table public.daily_closes
  add column if not exists gross_sales       numeric(14,2),
  add column if not exists card_payments     numeric(14,2) not null default 0,   -- card total on the POS report
  add column if not exists card_terminal     numeric(14,2),                      -- card terminal end-of-day (batch) total
  add column if not exists card_diff         numeric(14,2) generated always as (card_terminal - card_payments) stored,
  add column if not exists card_diff_reason  text,
  add column if not exists other_payments    numeric(14,2) not null default 0,   -- bank transfer, vouchers, invoice
  add column if not exists cash_tips         numeric(14,2) not null default 0,   -- gratuity left in cash
  add column if not exists card_tips         numeric(14,2) not null default 0,   -- gratuity added on cards
  add column if not exists note_service      text,   -- guests, service, complaints and praise
  add column if not exists note_kitchen      text,   -- kitchen, stock, 86'd items
  add column if not exists note_staff        text,   -- team: late, sick, sent home, cover
  add column if not exists note_maintenance  text,   -- broken, repairs needed
  add column if not exists note_incidents    text;   -- accidents, security, police, anything serious

-- A card difference needs a reason, like a cash difference.
alter table public.daily_closes drop constraint if exists daily_closes_card_diff_reason;
alter table public.daily_closes add constraint daily_closes_card_diff_reason
  check (card_terminal is null or card_terminal = card_payments or coalesce(trim(card_diff_reason), '') <> '') not valid;

alter table public.daily_closes drop constraint if exists daily_closes_amounts_not_negative;
alter table public.daily_closes add constraint daily_closes_amounts_not_negative
  check (coalesce(gross_sales, 0) >= 0 and card_payments >= 0 and coalesce(card_terminal, 0) >= 0
         and other_payments >= 0 and cash_tips >= 0 and card_tips >= 0) not valid;
