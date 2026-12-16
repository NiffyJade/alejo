-- First message to a brand-new walk-in who is not on the hotel's Telegram bot yet (run after 060).
--
-- A bot cannot message someone who has never opened it, but a normal Telegram account can message a phone number. A small program
-- (execution/telegram_sender.py) runs on the hotel's own PC, signed in as a Telegram account the hotel chooses, and sends ONE confirmation
-- with the hotel's bot link; the guest taps Start, is linked, and the bot takes over (reminders, stay code, thank-you).
--
-- Rules built in here, because a Telegram account that sends too much to strangers gets limited:
--   * OFF unless the hotel setting GUEST_OUTREACH is "on" (and the hotel has a bot username);
--   * only a guest who just gave their number, for a new booking (not Telegram, not Booking.com), booked or checked in, not ended;
--   * one message per phone number per 14 days (a second booking for the same number is not messaged again);
--   * never after the guest wrote STOP (guest_optouts), never between 22:00 and 07:00 hotel time;
--   * at most GUEST_OUTREACH_DAILY a day per hotel (default 40, at most 200);
--   * a line older than 2 days is dropped, and at most 3 tries.
-- The program reaches the database only through the edge function `guest-outreach` (a shared key), never with the service key.

create table if not exists guest_outreach (
  id         bigserial primary key,
  hotel_id   uuid not null references hotels(id) on delete cascade,
  booking_id uuid not null,
  guest_id   uuid,
  phone      text not null,
  phone_key  text not null,                         -- the last 10 digits: the same person written two ways is one number
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  sent_at    timestamptz,
  tries      int not null default 0,
  status     text not null default 'waiting' check (status in ('waiting', 'sent', 'not_on_telegram', 'bad_number', 'opted_out', 'skipped', 'failed')),
  last_error text
);
create index if not exists guest_outreach_waiting on guest_outreach (id) where status = 'waiting';
create index if not exists guest_outreach_phone on guest_outreach (hotel_id, phone_key, created_at);

create table if not exists guest_optouts (
  hotel_id   uuid not null references hotels(id) on delete cascade,
  phone_key  text not null,
  created_at timestamptz not null default now(),
  primary key (hotel_id, phone_key)
);

alter table guest_outreach enable row level security;
alter table guest_optouts enable row level security;
revoke all on guest_outreach, guest_optouts from anon, authenticated;
grant all on guest_outreach, guest_optouts to service_role;
grant usage, select on sequence guest_outreach_id_seq to service_role;

create or replace function phone_key(p text) returns text language sql immutable as $$
  select case when length(regexp_replace(coalesce(p, ''), '\D', '', 'g')) >= 10 then right(regexp_replace(p, '\D', '', 'g'), 10) end
$$;

create or replace function setting_on(p_hotel uuid, p_key text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from hotel_settings where hotel_id = p_hotel and key = p_key and lower(btrim(value)) in ('on', 'yes', 'true', '1'))
$$;

-- ---------------------------------------------------------------- the trigger: a new booking for a guest we cannot reach yet
create or replace function outreach_on_booking() returns trigger language plpgsql security definer set search_path = public as $$
declare g guests%rowtype; k text;
begin
  begin
    if coalesce(new.source, '') in ('telegram', 'booking.com') or new.status not in ('booked', 'checked_in')
       or new.check_out < (now() at time zone hotel_tz(new.hotel_id))::date then return null; end if;
    if not setting_on(new.hotel_id, 'GUEST_OUTREACH') then return null; end if;
    if coalesce((select bot_username from hotels where id = new.hotel_id), '') = '' then return null; end if;
    select * into g from guests where id = new.guest_id;
    k := phone_key(g.phone);
    if not found or g.telegram_chat_id is not null or k is null then return null; end if;     -- no number, or already on Telegram (sql/060 covers them)
    if exists (select 1 from guest_optouts where hotel_id = new.hotel_id and phone_key = k) then return null; end if;
    if exists (select 1 from guest_outreach where hotel_id = new.hotel_id and phone_key = k and created_at > now() - interval '14 days') then return null; end if;
    insert into guest_outreach (hotel_id, booking_id, guest_id, phone, phone_key) values (new.hotel_id, new.id, g.id, g.phone, k);
  exception when others then
    null;                                                                       -- never get in the way of a booking
  end;
  return null;
end $$;
drop trigger if exists outreach_booking_ins on bookings;
create trigger outreach_booking_ins after insert on bookings for each row execute function outreach_on_booking();

-- ---------------------------------------------------------------- what the edge function calls
-- Hands out at most p_limit waiting lines that may be sent right now (hotel's own day and night, its daily cap), and quietly closes the
-- ones that no longer need sending. Returns what the message needs: the booking and the other rooms booked with it.
create or replace function claim_guest_outreach(p_limit int default 3) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  update guest_outreach o set status = 'opted_out' where status = 'waiting' and exists (select 1 from guest_optouts x where x.hotel_id = o.hotel_id and x.phone_key = o.phone_key);
  update guest_outreach o set status = 'skipped', last_error = 'on Telegram now, or the booking is gone'
   where status = 'waiting' and (
         created_at < now() - interval '2 days'
      or not exists (select 1 from bookings b where b.id = o.booking_id and b.status in ('booked', 'checked_in'))
      or exists (select 1 from guests g where g.id = o.guest_id and g.telegram_chat_id is not null));
  with ready as (
    select o.*, row_number() over (partition by o.hotel_id order by o.id) as n,
           coalesce(nullif(regexp_replace((select value from hotel_settings s where s.hotel_id = o.hotel_id and s.key = 'GUEST_OUTREACH_DAILY'), '\D', '', 'g'), '')::int, 40) as cap
    from guest_outreach o
    where o.status = 'waiting' and o.tries < 3 and (o.claimed_at is null or o.claimed_at < now() - interval '5 minutes')
      and extract(hour from now() at time zone hotel_tz(o.hotel_id)) between 7 and 21
      and setting_on(o.hotel_id, 'GUEST_OUTREACH')
  ), allowed as (
    select r.id from ready r
    where r.n <= least(r.cap, 200) - (select count(*) from guest_outreach d where d.hotel_id = r.hotel_id and d.sent_at is not null
            and (d.sent_at at time zone hotel_tz(r.hotel_id))::date = (now() at time zone hotel_tz(r.hotel_id))::date)
  ), pick as (
    select o.id from guest_outreach o where o.id in (select id from allowed) and o.status = 'waiting'
    order by o.id limit greatest(1, least(coalesce(p_limit, 3), 20)) for update skip locked
  ), mark as (
    update guest_outreach o set claimed_at = now(), tries = o.tries + 1 from pick where o.id = pick.id returning o.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', m.id, 'hotel_id', m.hotel_id, 'phone', m.phone, 'at', m.created_at, 'tz', hotel_tz(m.hotel_id),
      'hotel_name', h.name, 'bot', h.bot_username, 'guest', g.name, 'token', b.start_token, 'status', b.status,
      'rooms', (select coalesce(jsonb_agg(jsonb_build_object('room_type', x.room_type, 'room_number', x.room_number, 'check_in', x.check_in, 'check_out', x.check_out)
                        order by x.check_in, x.id), '[]'::jsonb)
                from bookings x where x.hotel_id = b.hotel_id and x.status in ('booked', 'checked_in')
                 and (x.id = b.id or (b.group_id is not null and x.group_id = b.group_id) or (b.web_ref is not null and x.web_ref = b.web_ref)))
    ) order by m.id), '[]'::jsonb) into v
  from mark m join hotels h on h.id = m.hotel_id join bookings b on b.id = m.booking_id left join guests g on g.id = m.guest_id;
  return v;
end $$;

-- The program reports back. 'retry' puts the line back (and ends it as failed after the third try); everything else is final.
create or replace function finish_guest_outreach(p_id bigint, p_status text, p_note text default null) returns void
language sql security definer set search_path = public as $$
  update guest_outreach set
    status = case when p_status = 'retry' then (case when tries >= 3 then 'failed' else 'waiting' end)
                  when p_status in ('sent', 'not_on_telegram', 'bad_number', 'failed') then p_status else status end,
    sent_at = case when p_status = 'sent' then now() else sent_at end,
    last_error = left(p_note, 200)
  where id = p_id and status = 'waiting'
$$;

-- A guest wrote STOP: never message that number for this hotel again.
create or replace function optout_guest_outreach(p_id bigint) returns boolean
language plpgsql security definer set search_path = public as $$
declare o guest_outreach%rowtype;
begin
  select * into o from guest_outreach where id = p_id;
  if not found then return false; end if;
  insert into guest_optouts (hotel_id, phone_key) values (o.hotel_id, o.phone_key) on conflict do nothing;
  return true;
end $$;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('outreach_on_booking', 'claim_guest_outreach', 'finish_guest_outreach', 'optout_guest_outreach', 'setting_on') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;

select cron.schedule('guest-outreach-clean', '47 2 * * *', $$delete from public.guest_outreach where created_at < now() - interval '60 days'$$);
