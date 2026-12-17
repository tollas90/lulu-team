# Belgrade group back office

HR, rota, Close the day and a group "mother board" for 20+ Belgrade restaurants, built on
Supabase (database, sign-in, files, server functions), GitHub (code) and Cloudflare Pages (pages).
Pilot restaurant: Bottega, Galerija.

Blueprint: https://claude.ai/artifact/NXBsT3NARzYzeZQ9ArSW1h

## What is here so far

| Path | What it is |
|---|---|
| `supabase/migrations/…_baseline.sql` | The whole database in one starting file: tables, access rules (row level security), labour and pay rules, scheduled jobs. New changes go in new files after it |
| `supabase/migrations_archive/` | The 41 step-by-step files the baseline was made from (history only, nothing runs them) |
| `supabase/seed.sql` | Serbian rule pack, 2027 public holidays, the Bottega restaurant and starting departments |
| `supabase/tests/` | Local tests for the access and labour rules (`./tests/run_local.sh`) |
| `supabase/local/` | A stand-in for Supabase's sign-in, for local tests only |

## Roles

| Role | Sees and does |
|---|---|
| staff | Own restaurant: colleagues' names, published rota, own hours and requests |
| manager | Their restaurant: rota, hours, requests, Close the day; asks for pay changes, sees no pay figures |
| gm | As manager, plus pay rates and approving pay changes for their restaurant; mother board for their restaurant |
| area_manager | As manager, for each restaurant assigned |
| group_hr | Every restaurant: people, pay, requests |
| owner | Everything, plus group settings and the labour rules switch |

Two-person rules are built into the tables: nobody decides their own leave request, and whoever asks for a
pay change cannot approve it. A cash difference at Close the day needs a reason and a witness other than the
person closing.

## Labour rules switch

`group_settings.rules_on` switches the Serbian rule pack on or off for the whole group;
`restaurants.rules_override` overrides it for one restaurant. Rule values live in `rule_packs`, not in code.
They come from a 2026 summary of the Serbian Labour Law and must be checked by a Serbian employment lawyer
or the payroll provider before go-live.

## Running the tests

Needs a local Postgres 15 or newer. Never run against the real Supabase project.

```
PGHOST=/tmp PGPORT=54329 ./supabase/tests/run_local.sh
```

## Pages build and copy protection
Cloudflare Pages runs `bash belgrade/build.sh` and serves `belgrade/dist` (minified JavaScript and CSS).
Visitors who are not signed in get only the sign-in page (`web/door.js`). `functions/_middleware.js` hands out
`app.js` only with a sign-in Supabase accepts (the `lg_at` cookie that door.js keeps in step with the session).
