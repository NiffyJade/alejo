-- What visitors asked for on the website's booking form, kept 30 days (run after 053; safe to re-run).
--
-- The form already asks Alejo whether the chosen rooms are free (sql/040, web_check). This keeps the question and the answer, so the
-- hotel can see which dates and rooms people wanted and when it had to say "full". No name or number: `visitor` is a hash.
-- One row per visitor, stay and choice of rooms; asking the same again only moves its time. Only the `web-guest` edge function writes.
-- Managers and up of that hotel read it on the Enquiries page.

create table if not exists web_searches (
  id        bigserial primary key,
  hotel_id  uuid not null references hotels(id) on delete cascade,
  visitor   text not null,
  at        timestamptz not null default now(),
  check_in  date not null,
  check_out date not null check (check_out > check_in),
  picked    text not null,                      -- "Studio Room x1, Suite x2": the choice, as one word for the unique key
  rooms     jsonb not null,                     -- [{"type": "Studio Room", "qty": 2, "free": 1}]; "free" only where there was not enough
  is_full   boolean not null default false,
  unique (hotel_id, visitor, check_in, check_out, picked)
);
create index if not exists web_searches_hotel_at on web_searches (hotel_id, at desc);

alter table web_searches enable row level security;
drop policy if exists manager_read on web_searches;
create policy manager_read on web_searches for select to authenticated
  using (has_role(hotel_id, 'manager') and at > now() - interval '30 days');
revoke all on web_searches from anon, authenticated;
grant select on web_searches to authenticated;
grant all on web_searches to service_role;
grant usage, select on sequence web_searches_id_seq to service_role;

select cron.schedule('web-searches-30-days', '22 2 * * *', $$delete from public.web_searches where at < now() - interval '30 days'$$);
