-- Staff alerts: a Telegram message to the hotel's staff group whenever a booking is made, a guest is checked in, or a guest is
-- checked out (run after 054; safe to re-run).
--
-- One trigger on `bookings` sees every way a booking is made or changed (walk-in, phone, Booking.com, the website, the phone
-- assistant, staff in the dashboard, a guest's tap in Telegram), so no screen can forget to announce. The trigger only writes a line
-- in `staff_alerts`. A small edge function (`staff-alerts`) reads the waiting lines, joins the rooms of one booking into one message,
-- and sends it with that hotel's own bot to that hotel's staff group (hotels.staff_chat_id). A database job nudges the function every
-- 30 seconds, but only when something is waiting, so it costs nothing on a quiet night.
--
-- What is announced:
--   booked        a new booking, from any source except Telegram (the Telegram bot already tells staff about its own bookings)
--   checked_in    a stay moves from booked to checked in
--   checked_out   a stay moves from checked in to checked out
--   auto_closed   the nightly scheduler closed a stay nobody checked out (one summary message, not one per stay)
-- To switch a hotel's alerts off, set the hotel setting BOOKING_ALERTS to "off".
-- A failure here never stops a booking: the trigger swallows its own errors.

create extension if not exists pg_net with schema extensions;

create table if not exists staff_alerts (
  id         bigserial primary key,
  hotel_id   uuid not null references hotels(id) on delete cascade,
  kind       text not null check (kind in ('booked', 'checked_in', 'checked_out', 'auto_closed')),
  booking_id uuid not null,                       -- no foreign key: a line may outlive a deleted booking
  actor      text,                                -- the staff login (email) that did it; null = the bot, the phone assistant or the scheduler
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  sent_at    timestamptz,
  tries      int not null default 0,
  last_error text
);
create index if not exists staff_alerts_waiting on staff_alerts (id) where sent_at is null;

alter table staff_alerts enable row level security;
revoke all on staff_alerts from anon, authenticated;
grant all on staff_alerts to service_role;
grant usage, select on sequence staff_alerts_id_seq to service_role;

-- ---------------------------------------------------------------- the trigger
create or replace function alert_on_booking() returns trigger language plpgsql security definer set search_path = public as $$
declare k text; who text := nullif(jwt_email(), '');
begin
  begin
    if exists (select 1 from hotel_settings where hotel_id = new.hotel_id and key = 'BOOKING_ALERTS' and lower(btrim(value)) in ('off', 'no', 'false', '0')) then
      return null;
    end if;
    if tg_op = 'INSERT' then
      if coalesce(new.source, '') = 'telegram' then return null; end if;      -- the Telegram bot announces its own bookings
      k := 'booked';
    elsif new.status is distinct from old.status then
      if new.status = 'checked_in' and old.status = 'booked' then
        k := 'checked_in';
      elsif new.status = 'checked_out' and old.status = 'checked_in' then
        -- no login and already past the check-out day: the nightly scheduler closed it, nobody did
        k := case when who is null and new.check_out < (now() at time zone hotel_tz(new.hotel_id))::date then 'auto_closed' else 'checked_out' end;
      end if;
    end if;
    if k is not null then
      insert into staff_alerts (hotel_id, kind, booking_id, actor) values (new.hotel_id, k, new.id, who);
    end if;
  exception when others then
    null;                                                                       -- never get in the way of a booking
  end;
  return null;
end $$;
drop trigger if exists alert_booking_ins on bookings;
create trigger alert_booking_ins after insert on bookings for each row execute function alert_on_booking();
drop trigger if exists alert_booking_upd on bookings;
create trigger alert_booking_upd after update of status on bookings for each row execute function alert_on_booking();

-- ---------------------------------------------------------------- what the edge function calls
-- Takes the waiting lines (not one taken in the last 2 minutes, at most 5 tries each) and returns them with what the message needs.
create or replace function claim_staff_alerts(p_limit int default 200) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  with pick as (
    select id from staff_alerts
    where sent_at is null and tries < 5 and (claimed_at is null or claimed_at < now() - interval '2 minutes')
    order by id limit greatest(1, least(coalesce(p_limit, 200), 500)) for update skip locked
  ), mark as (
    update staff_alerts a set claimed_at = now(), tries = a.tries + 1 from pick where a.id = pick.id returning a.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', m.id, 'hotel_id', m.hotel_id, 'kind', m.kind, 'booking_id', m.booking_id, 'at', m.created_at,
      'by', (select s.name from staff_users s where s.hotel_id = m.hotel_id and lower(s.email) = m.actor limit 1),
      'tz', hotel_tz(m.hotel_id),
      'booking', case when b.id is null then null else jsonb_build_object(
          'group_id', b.group_id, 'guest', g.name, 'phone', g.phone, 'room_type', b.room_type, 'room_number', b.room_number,
          'check_in', b.check_in, 'check_out', b.check_out, 'status', b.status, 'source', b.source, 'by_login', m.actor is not null,
          'total', (b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0),
          'paid', coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0),
          'method', (select p.method from booking_payments p where p.booking_id = b.id and p.amount > 0 order by p.created_at desc, p.id desc limit 1)) end
    ) order by m.id), '[]'::jsonb) into v
  from mark m
  left join bookings b on b.id = m.booking_id
  left join guests g on g.id = b.guest_id
  left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type;
  return v;
end $$;

-- The function reports back: sent (or deliberately dropped), or failed (the line stays and is taken again after 2 minutes).
create or replace function finish_staff_alerts(p_ids bigint[], p_ok boolean, p_note text default null) returns void
language sql security definer set search_path = public as $$
  update staff_alerts set sent_at = case when p_ok then now() else null end, last_error = left(p_note, 200) where id = any(p_ids)
$$;

-- ---------------------------------------------------------------- the nudge and the housekeeping
create or replace function flush_staff_alerts() returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from staff_alerts where sent_at is null and tries < 5 and (claimed_at is null or claimed_at < now() - interval '2 minutes')) then
    perform net.http_post(url := 'https://uavlejanscnsvjdxfslh.supabase.co/functions/v1/staff-alerts',
                          headers := '{"content-type": "application/json"}'::jsonb, body := '{}'::jsonb, timeout_milliseconds := 20000);
  end if;
end $$;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('alert_on_booking', 'claim_staff_alerts', 'finish_staff_alerts', 'flush_staff_alerts') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;

create extension if not exists pg_cron;
select cron.schedule('staff-alerts-flush', '30 seconds', 'select public.flush_staff_alerts()');
select cron.schedule('staff-alerts-clean', '41 2 * * *', $$delete from public.staff_alerts where created_at < now() - interval '14 days'$$);
