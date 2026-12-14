-- TEST ONLY: give two made-up test staff a PIN so the staff sign-in can be tried.
-- Ana Marković (head waiter) PIN 2580, Marko Obradović (head bartender) PIN 3691.
insert into public.staff_pins (person_id, pin_hash)
select id, extensions.crypt(x.pin, extensions.gen_salt('bf', 8))
from public.people p join (values ('Ana Marković', '2580'), ('Marko Obradović', '3691')) x(name, pin) on p.full_name = x.name
where p.email like '%@test.bottega.invalid'
on conflict (person_id) do update set pin_hash = excluded.pin_hash, failed = 0, locked_until = null;
select p.full_name from public.staff_pins s join public.people p on p.id = s.person_id;
