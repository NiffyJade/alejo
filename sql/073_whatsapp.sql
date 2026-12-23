-- WhatsApp channel (run after 072; safe to re-run).
--
-- A hotel's WhatsApp Business number talks to Alejo through the `whatsapp-webhook` edge function.
--   whatsapp_numbers   which Meta "phone number id" belongs to which hotel (one row per number; a hotel may have several).
--                      Only the platform admin adds a row, with the service key: nothing in the dashboard writes it.
--   whatsapp_messages  every message in and out, kept 30 days: the last few turns give the AI its context, the dashboard shows the whole
--                      chat (guest, AI and staff) and lets staff reply, and the unique `wa_message_id` makes sure a message Meta sends twice
--                      (it retries when it does not hear back in time) is answered once. Staff of that hotel read it; nobody changes it from the dashboard.
-- The access token and app secret are edge-function secrets, not table columns, so no dashboard user can read them.

create table if not exists whatsapp_numbers (
  phone_number_id text primary key,                          -- Meta's id for the number (not the number itself)
  hotel_id        uuid not null references hotels(id) on delete cascade,
  display_phone   text not null,                             -- as the hotel's guests know it, e.g. +234 811 361 9396
  waba_id         text,                                      -- Meta's WhatsApp Business Account id
  active          boolean not null default true,
  created_at      timestamptz not null default now()
);
create index if not exists whatsapp_numbers_hotel on whatsapp_numbers (hotel_id);

create table if not exists whatsapp_messages (
  id            bigserial primary key,
  hotel_id      uuid not null references hotels(id) on delete cascade,
  wa_id         text not null,                               -- the guest's number as WhatsApp gives it: digits only, country code first (234...)
  number_id     text,                                        -- which of the hotel's numbers the chat is on (whatsapp_numbers.phone_number_id)
  name          text,                                        -- the guest's WhatsApp profile name, on what they send
  by            text,                                        -- who wrote it, on what staff send from the dashboard; null on what the AI sends
  direction     text not null check (direction in ('in', 'out')),
  wa_message_id text,                                        -- Meta's id for a guest's message; null for what we send
  body          text not null,
  at            timestamptz not null default now(),
  outcome       text check (outcome in ('answered', 'unanswered', 'staff'))   -- on what we send: did the guest get an answer, or is staff needed
);
create unique index if not exists whatsapp_messages_once on whatsapp_messages (wa_message_id) where wa_message_id is not null;
create index if not exists whatsapp_messages_chat on whatsapp_messages (hotel_id, wa_id, at desc);

alter table whatsapp_numbers  enable row level security;
alter table whatsapp_messages enable row level security;
drop policy if exists manager_read on whatsapp_messages;
drop policy if exists staff_read on whatsapp_messages;
create policy staff_read on whatsapp_messages for select to authenticated
  using (is_hotel_staff(hotel_id) and at > now() - interval '30 days');
revoke all on whatsapp_numbers, whatsapp_messages from anon, authenticated;
grant select on whatsapp_messages to authenticated;
grant all on whatsapp_numbers, whatsapp_messages to service_role;
grant usage, select on sequence whatsapp_messages_id_seq to service_role;

-- every night at 02:23 UTC; scheduling the same name again replaces the job
create extension if not exists pg_cron;
select cron.schedule('whatsapp-messages-30-days', '23 2 * * *', $$delete from public.whatsapp_messages where at < now() - interval '30 days'$$);

-- the dashboard hears about a new message at once
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'whatsapp_messages') then
    alter publication supabase_realtime add table public.whatsapp_messages;
  end if;
end $$;
