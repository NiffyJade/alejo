-- Activity log: who did what, and when (run after 037; safe to re-run).
--
-- The database writes this itself, from triggers on the tables staff change, so no screen can forget to record something and the
-- Telegram bot's bookings are caught too. Each row: when, which login (staff email), what, and a plain sentence. A change made by the
-- bot, the scheduler or Alejo's own tools has no login (actor is empty) and the page shows it as "Alejo (automatic)".
-- Recorded: bookings (made, checked in/out, cancelled, room number, dates, discount), payments and refunds, blocked rooms, other
-- bookings (event hall, gym...), room types (price, number of rooms, name, on/off), the hotel's settings and answers (staff only; the
-- value of a setting is shown only for harmless keys), guest details, services you sell, the team, and sign-ins.
-- Who may read it: managers and the owner of that hotel. Nobody can change or delete a row from the dashboard.

create table if not exists activity_log (
  id          bigserial primary key,
  hotel_id    uuid not null references hotels(id) on delete cascade,
  at          timestamptz not null default now(),
  actor       text,                                   -- the staff login (email); null = automatic
  action      text not null,
  object_type text,
  object_id   text,
  summary     text not null,
  details     jsonb
);
create index if not exists activity_log_hotel_at_idx    on activity_log (hotel_id, at desc);
create index if not exists activity_log_hotel_actor_idx on activity_log (hotel_id, actor, at desc);
alter table activity_log enable row level security;
drop policy if exists manager_read on activity_log;
create policy manager_read on activity_log for select to authenticated using (has_role(hotel_id, 'manager'));
revoke all on activity_log from anon, authenticated;
grant select on activity_log to authenticated;
grant all on activity_log to service_role;
grant usage, select on sequence activity_log_id_seq to service_role;

create or replace function log_activity(p_hotel uuid, p_action text, p_type text, p_id text, p_summary text, p_details jsonb default null) returns void
language sql security definer set search_path = public as $$
  insert into activity_log (hotel_id, actor, action, object_type, object_id, summary, details)
  values (p_hotel, nullif(jwt_email(), ''), p_action, p_type, p_id, left(p_summary, 400), p_details)
$$;

-- small helpers for the sentences
create or replace function act_money(n numeric) returns text language sql immutable as $$
  select '₦' || to_char(round(coalesce(n, 0)), 'FM999,999,999,990')
$$;
create or replace function act_day(d date) returns text language sql immutable as $$ select to_char(d, 'FMDy FMDD Mon') $$;
create or replace function act_guest(g uuid) returns text language sql stable security definer set search_path = public as $$
  select coalesce((select name from guests where id = g), 'a guest')
$$;

-- ---------------------------------------------------------------- bookings
create or replace function activity_on_booking() returns trigger language plpgsql security definer set search_path = public as $$
declare
  g text := act_guest(new.guest_id);
  what text := new.room_type || ' for ' || g || ', ' || act_day(new.check_in) || ' to ' || act_day(new.check_out);
  n int := new.check_out - new.check_in;
  ref text := upper(left(new.id::text, 8));
begin
  if tg_op = 'INSERT' then
    perform log_activity(new.hotel_id, 'booking_created', 'booking', new.id::text,
      'Booked ' || what || ' (' || n || ' night' || case when n = 1 then '' else 's' end || ')'
        || case when new.discount_percent > 0 then ', ' || trim(trailing '.' from trim(trailing '0' from new.discount_percent::text)) || '% discount' else '' end
        || ', ' || coalesce(case new.source when 'telegram' then 'on Telegram' when 'booking.com' then 'from Booking.com' when 'walk-in' then 'walk-in' when 'phone' then 'by phone' else new.source end, 'source not recorded')
        || case when new.status = 'checked_in' then ', checked in at once' else '' end,
      jsonb_build_object('ref', ref, 'guest', g, 'source', new.source, 'room_type', new.room_type));
    return null;
  end if;
  if new.status is distinct from old.status then
    perform log_activity(new.hotel_id,
      case new.status when 'checked_in' then 'checked_in' when 'checked_out' then 'checked_out' when 'cancelled' then 'booking_cancelled' else 'status_changed' end,
      'booking', new.id::text,
      case new.status when 'checked_in' then 'Checked in ' when 'checked_out' then 'Checked out ' when 'cancelled' then 'Cancelled the booking of ' else 'Changed the status of ' end
        || g || ', ' || new.room_type || ', ' || act_day(new.check_in) || ' to ' || act_day(new.check_out)
        || case when new.status = 'cancelled' and new.cancel_reason is not null then ' (' || new.cancel_reason || ')' else '' end,
      jsonb_build_object('ref', ref, 'guest', g));
  end if;
  if new.room_number is distinct from old.room_number then
    perform log_activity(new.hotel_id, 'room_assigned', 'booking', new.id::text,
      case when new.room_number is null then 'Took room ' || old.room_number || ' off ' || g || '''s stay' else 'Put ' || g || ' in room ' || new.room_number end,
      jsonb_build_object('ref', ref));
  end if;
  if new.discount_percent is distinct from old.discount_percent then
    perform log_activity(new.hotel_id, 'discount_changed', 'booking', new.id::text,
      case when new.discount_percent = 0 then 'Removed the discount on ' || g || '''s stay'
           else 'Gave ' || g || ' ' || trim(trailing '.' from trim(trailing '0' from new.discount_percent::text)) || '% off' || case when old.discount_percent > 0 then ' (was ' || trim(trailing '.' from trim(trailing '0' from old.discount_percent::text)) || '%)' else '' end
                || case when new.discount_reason is not null then ': ' || new.discount_reason else '' end end,
      jsonb_build_object('ref', ref, 'percent', new.discount_percent));
  end if;
  if (new.check_in, new.check_out) is distinct from (old.check_in, old.check_out) then
    perform log_activity(new.hotel_id, 'dates_changed', 'booking', new.id::text,
      'Changed the dates of ' || g || '''s stay: ' || act_day(old.check_in) || ' to ' || act_day(old.check_out) || ' became ' || act_day(new.check_in) || ' to ' || act_day(new.check_out),
      jsonb_build_object('ref', ref));
  end if;
  return null;
end $$;
drop trigger if exists activity_booking_ins on bookings;
create trigger activity_booking_ins after insert on bookings for each row execute function activity_on_booking();
drop trigger if exists activity_booking_upd on bookings;
create trigger activity_booking_upd after update of status, room_number, discount_percent, check_in, check_out on bookings
  for each row execute function activity_on_booking();

-- ---------------------------------------------------------------- payments
create or replace function activity_on_payment() returns trigger language plpgsql security definer set search_path = public as $$
declare b bookings%rowtype;
begin
  select * into b from bookings where id = new.booking_id;
  perform log_activity(new.hotel_id, case when new.amount > 0 then 'payment' else 'refund' end, 'booking', new.booking_id::text,
    case when new.amount > 0 then 'Recorded a payment of ' else 'Recorded a refund of ' end || act_money(abs(new.amount))
      || ' (' || coalesce(nullif(new.method, ''), 'method not recorded') || ') for ' || act_guest(b.guest_id) || ', ' || b.room_type || ', ' || act_day(b.check_in) || ' to ' || act_day(b.check_out),
    jsonb_build_object('amount', new.amount, 'method', new.method));
  return null;
end $$;
drop trigger if exists activity_payment on booking_payments;
create trigger activity_payment after insert on booking_payments for each row execute function activity_on_payment();

-- ---------------------------------------------------------------- blocked rooms
create or replace function activity_on_block() returns trigger language plpgsql security definer set search_path = public as $$
declare r room_blocks%rowtype := case when tg_op = 'DELETE' then old else new end;
begin
  perform log_activity(r.hotel_id, case when tg_op = 'DELETE' then 'block_removed' else 'rooms_blocked' end, 'block', r.id::text,
    case when tg_op = 'DELETE' then 'Put back ' else 'Blocked ' end || r.rooms || ' ' || r.room_type || ' room' || case when r.rooms = 1 then '' else 's' end
      || ', ' || act_day(r.start_date) || ' to ' || act_day(r.end_date) || case when r.reason is not null and tg_op <> 'DELETE' then ' (' || r.reason || ')' else '' end,
    null);
  return null;
end $$;
drop trigger if exists activity_block on room_blocks;
create trigger activity_block after insert or delete on room_blocks for each row execute function activity_on_block();

-- ---------------------------------------------------------------- event hall, gym, pool and other bookings
create or replace function activity_on_service() returns trigger language plpgsql security definer set search_path = public as $$
declare svc text;
begin
  select name into svc from hotel_services where id = new.service_id;
  if tg_op = 'INSERT' then
    perform log_activity(new.hotel_id, 'service_booked', 'service_booking', new.id::text,
      'Booked ' || coalesce(svc, 'a service') || ' for ' || new.customer_name || ', ' || act_day(new.starts_on) || ', ' || act_money(new.amount), jsonb_build_object('service', svc));
  elsif new.status is distinct from old.status and new.status = 'cancelled' then
    perform log_activity(new.hotel_id, 'service_cancelled', 'service_booking', new.id::text,
      'Cancelled ' || coalesce(svc, 'a service') || ' for ' || new.customer_name || ', ' || act_day(new.starts_on), jsonb_build_object('service', svc));
  end if;
  return null;
end $$;
drop trigger if exists activity_service on service_bookings;
create trigger activity_service after insert or update of status on service_bookings for each row execute function activity_on_service();

create or replace function activity_on_service_payment() returns trigger language plpgsql security definer set search_path = public as $$
declare sb service_bookings%rowtype; svc text;
begin
  select * into sb from service_bookings where id = new.booking_id;
  select name into svc from hotel_services where id = sb.service_id;
  perform log_activity(new.hotel_id, case when new.amount > 0 then 'payment' else 'refund' end, 'service_booking', new.booking_id::text,
    case when new.amount > 0 then 'Recorded a payment of ' else 'Recorded a refund of ' end || act_money(abs(new.amount)) || ' (' || coalesce(nullif(new.method, ''), 'method not recorded')
      || ') for ' || coalesce(svc, 'a service') || ', ' || sb.customer_name, jsonb_build_object('amount', new.amount));
  return null;
end $$;
drop trigger if exists activity_service_payment on service_payments;
create trigger activity_service_payment after insert on service_payments for each row execute function activity_on_service_payment();

-- ---------------------------------------------------------------- room types, services you sell
create or replace function activity_on_room_type() returns trigger language plpgsql security definer set search_path = public as $$
declare parts text := '';
begin
  if tg_op = 'INSERT' then
    perform log_activity(new.hotel_id, 'room_type_changed', 'room_type', new.name, 'Added room type ' || new.name || ': ' || new.total_rooms || ' rooms at ' || act_money(new.nightly_rate) || ' a night', null);
  elsif tg_op = 'DELETE' then
    perform log_activity(old.hotel_id, 'room_type_changed', 'room_type', old.name, 'Removed room type ' || old.name, null);
  else
    if new.name is distinct from old.name then parts := parts || ' renamed from ' || old.name || ';'; end if;
    if new.nightly_rate is distinct from old.nightly_rate then parts := parts || ' price ' || act_money(old.nightly_rate) || ' to ' || act_money(new.nightly_rate) || ';'; end if;
    if new.total_rooms is distinct from old.total_rooms then parts := parts || ' rooms ' || old.total_rooms || ' to ' || new.total_rooms || ';'; end if;
    if new.active is distinct from old.active then parts := parts || case when new.active then ' switched on;' else ' switched off;' end; end if;
    if parts <> '' then
      perform log_activity(new.hotel_id, 'room_type_changed', 'room_type', new.name, 'Room type ' || new.name || ':' || trim(trailing ';' from parts), null);
    end if;
  end if;
  return null;
end $$;
drop trigger if exists activity_room_type on room_types;
create trigger activity_room_type after insert or delete or update of name, nightly_rate, total_rooms, active on room_types for each row execute function activity_on_room_type();

create or replace function activity_on_hotel_service() returns trigger language plpgsql security definer set search_path = public as $$
declare r hotel_services%rowtype := case when tg_op = 'DELETE' then old else new end;
begin
  if tg_op = 'UPDATE' and (new.price, new.unit, new.active, new.name, new.exclusive) is not distinct from (old.price, old.unit, old.active, old.name, old.exclusive) then return null; end if;
  perform log_activity(r.hotel_id, 'service_changed', 'service', r.id::text,
    case tg_op when 'INSERT' then 'Added the service ' || r.name || ' at ' || act_money(r.price) when 'DELETE' then 'Removed the service ' || r.name
      else 'Changed the service ' || r.name || ': ' || act_money(r.price) || case when r.active then '' else ', switched off' end end, null);
  return null;
end $$;
drop trigger if exists activity_hotel_service on hotel_services;
create trigger activity_hotel_service after insert or delete or update on hotel_services for each row execute function activity_on_hotel_service();

-- ---------------------------------------------------------------- settings and answers (a person did it: the bot's own writes are skipped)
create or replace function activity_on_setting() returns trigger language plpgsql security definer set search_path = public as $$
declare r hotel_settings%rowtype := case when tg_op = 'DELETE' then old else new end;
begin
  if nullif(jwt_email(), '') is null then return null; end if;
  if tg_op = 'UPDATE' and new.value is not distinct from old.value then return null; end if;
  perform log_activity(r.hotel_id, 'setting_changed', 'setting', r.key,
    'Changed the setting ' || r.key || case when r.key in ('HOTEL_NAME', 'CHECKIN_TIME', 'CHECKOUT_TIME', 'BOOKINGCOM_SYNC', 'DAILY_DIGEST', 'DAILY_DIGEST_HOUR', 'FOLLOWUP_ENABLED', 'DISCOUNT_STAFF_MAX_PERCENT')
                                            then ' to ' || coalesce(nullif(r.value, ''), 'empty') else '' end, null);
  return null;
end $$;
drop trigger if exists activity_setting on hotel_settings;
create trigger activity_setting after insert or delete or update on hotel_settings for each row execute function activity_on_setting();

create or replace function activity_on_answer() returns trigger language plpgsql security definer set search_path = public as $$
declare r knowledge_entries%rowtype := case when tg_op = 'DELETE' then old else new end;
begin
  if nullif(jwt_email(), '') is null then return null; end if;
  if tg_op = 'UPDATE' and (new.question, new.answer) is not distinct from (old.question, old.answer) then return null; end if;
  perform log_activity(r.hotel_id, 'answer_changed', 'answer', r.id::text,
    case tg_op when 'INSERT' then 'Added an answer to "' when 'DELETE' then 'Deleted the answer to "' else 'Changed the answer to "' end || left(r.question, 80) || '"', null);
  return null;
end $$;
drop trigger if exists activity_answer on knowledge_entries;
create trigger activity_answer after insert or delete or update on knowledge_entries for each row execute function activity_on_answer();

-- ---------------------------------------------------------------- guests and the team
create or replace function activity_on_guest() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if nullif(jwt_email(), '') is null then return null; end if;
  if (new.name, new.phone, new.notes, new.usual_discount) is not distinct from (old.name, old.phone, old.notes, old.usual_discount) then return null; end if;
  perform log_activity(new.hotel_id, 'guest_edited', 'guest', new.id::text, 'Edited the details of guest ' || new.name, null);
  return null;
end $$;
drop trigger if exists activity_guest on guests;
create trigger activity_guest after update of name, phone, notes, usual_discount on guests for each row execute function activity_on_guest();

create or replace function activity_on_team() returns trigger language plpgsql security definer set search_path = public as $$
declare r staff_users%rowtype := case when tg_op = 'DELETE' then old else new end;
begin
  if tg_op = 'UPDATE' and new.role is not distinct from old.role then return null; end if;
  perform log_activity(r.hotel_id, 'team_changed', 'team', r.email,
    case tg_op when 'INSERT' then 'Added ' || coalesce(r.name, r.email) || ' to the team as ' || r.role when 'DELETE' then 'Removed ' || coalesce(r.name, r.email) || ' from the team'
      else 'Changed the role of ' || coalesce(r.name, r.email) || ' to ' || r.role end, null);
  return null;
end $$;
drop trigger if exists activity_team on staff_users;
create trigger activity_team after insert or delete or update of role on staff_users for each row execute function activity_on_team();

-- ---------------------------------------------------------------- sign-ins (the dashboard calls this once per visit; one row per person per 30 minutes)
create or replace function note_signin(p_hotel uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_who text := nullif(jwt_email(), '');
begin
  if v_who is null or not is_hotel_staff(p_hotel) then return; end if;
  if exists (select 1 from activity_log where hotel_id = p_hotel and actor = v_who and action = 'signed_in' and at > now() - interval '30 minutes') then return; end if;
  perform log_activity(p_hotel, 'signed_in', 'login', v_who, 'Signed in to the dashboard', null);
end $$;

-- ---------------------------------------------------------------- reading it: managers and the owner
create or replace function activity_feed(p_hotel uuid, p_from timestamptz, p_to timestamptz, p_actor text default null, p_action text default null,
                                         p_limit int default 200) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not coalesce(has_role(p_hotel, 'manager'), false) then raise exception 'Only a manager or the owner can see the activity log.' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'at', a.at, 'actor', a.actor, 'actor_name', s.name, 'actor_role', s.role, 'action', a.action,
                                               'object_type', a.object_type, 'object_id', a.object_id, 'summary', a.summary) order by a.at desc, a.id desc), '[]'::jsonb) into v
  from (select * from activity_log x where x.hotel_id = p_hotel and x.at >= p_from and x.at < p_to
          and (p_actor is null or p_actor = '' or (p_actor = '(automatic)' and x.actor is null) or x.actor = lower(p_actor))
          and (p_action is null or p_action = '' or x.action = p_action)
        order by x.at desc, x.id desc limit greatest(1, least(coalesce(p_limit, 200), 1000))) a
  left join staff_users s on s.hotel_id = a.hotel_id and lower(s.email) = a.actor;
  return v;
end $$;

-- what each login did in the period: one line per person
create or replace function activity_summary(p_hotel uuid, p_from timestamptz, p_to timestamptz) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  if not coalesce(has_role(p_hotel, 'manager'), false) then raise exception 'Only a manager or the owner can see the activity log.' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(row order by (row->>'actions')::int desc), '[]'::jsonb) into v
  from (
    select jsonb_build_object(
      'actor', a.actor, 'name', max(s.name), 'role', max(s.role),
      'actions', count(*) filter (where a.action <> 'signed_in'),
      'bookings', count(*) filter (where a.action = 'booking_created'),
      'check_ins', count(*) filter (where a.action = 'checked_in'),
      'check_outs', count(*) filter (where a.action = 'checked_out'),
      'cancellations', count(*) filter (where a.action = 'booking_cancelled'),
      'payments', count(*) filter (where a.action = 'payment'),
      'discounts', count(*) filter (where a.action = 'discount_changed' or (a.action = 'booking_created' and a.summary like '%\% discount%')),
      'sign_ins', count(*) filter (where a.action = 'signed_in'),
      'first', min(a.at), 'last', max(a.at)) as row
    from activity_log a
    left join staff_users s on s.hotel_id = a.hotel_id and lower(s.email) = a.actor
    where a.hotel_id = p_hotel and a.at >= p_from and a.at < p_to
    group by a.actor
  ) t;
  return v;
end $$;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('log_activity', 'act_money', 'act_day', 'act_guest', 'activity_on_booking', 'activity_on_payment', 'activity_on_block', 'activity_on_service',
                             'activity_on_service_payment', 'activity_on_room_type', 'activity_on_hotel_service', 'activity_on_setting', 'activity_on_answer',
                             'activity_on_guest', 'activity_on_team') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('note_signin', 'activity_feed', 'activity_summary') loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
end $$;
