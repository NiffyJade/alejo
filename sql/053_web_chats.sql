-- Website chats, kept 30 days (run after 052; safe to re-run).
--
-- One row per question a visitor typed in the chat window on a hotel's website, with what Alejo replied. Only the `web-guest`
-- edge function writes, and only for a chat window that tells the visitor the chat is saved. Managers and up of that hotel read it
-- on the Enquiries page. Nobody can change it from the dashboard. Rows are deleted after 30 days by the job at the bottom.

create table if not exists web_chats (
  id       bigserial primary key,
  hotel_id uuid not null references hotels(id) on delete cascade,
  convo    text not null,                       -- a random id for one browser tab, so the messages of one chat stay together
  at       timestamptz not null default now(),
  question text not null,
  reply    text not null,
  outcome  text not null default 'answered' check (outcome in ('answered', 'unanswered', 'staff'))
);
create index if not exists web_chats_hotel_at on web_chats (hotel_id, at desc);

alter table web_chats enable row level security;
drop policy if exists manager_read on web_chats;
create policy manager_read on web_chats for select to authenticated
  using (has_role(hotel_id, 'manager') and at > now() - interval '30 days');
revoke all on web_chats from anon, authenticated;
grant select on web_chats to authenticated;
grant all on web_chats to service_role;
grant usage, select on sequence web_chats_id_seq to service_role;

-- every night at 02:17 UTC (03:17 in Lagos); scheduling the same name again replaces the job
create extension if not exists pg_cron;
select cron.schedule('web-chats-30-days', '17 2 * * *', $$delete from public.web_chats where at < now() - interval '30 days'$$);
