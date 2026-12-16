-- Push notifications to staff phones and computers (run after 061; safe to re-run).
--
-- A staff member switches them on in the dashboard ("Notifications"), per device and per hotel, and picks what they want:
--   booking   a new booking, a check-in, a check-out
--   request   a guest's request, complaint, emergency or question that needs a person
--   chat      a website visitor asked for a callback, or asked something the bot could not answer (managers only)
--   payment   a website payment arrived, or money arrived with no booking
-- Triggers write a line in `push_events`; a database job nudges the `push-send` edge function while a line waits, and the function
-- sends it to the devices that asked for it. It is separate from the Telegram staff alerts (sql/055): neither switches the other off.
-- Nobody gets a push for what they did themselves. A failure here never stops a booking: the triggers swallow their own errors.

create extension if not exists pg_net with schema extensions;

create table if not exists push_subscriptions (        -- one row per device per hotel
  id         bigserial primary key,
  hotel_id   uuid not null references hotels(id) on delete cascade,
  email      text not null,                            -- the staff login that switched it on; checked again at every send
  endpoint   text not null,
  p256dh     text not null,
  auth       text not null,
  kinds      text[] not null,
  device     text,
  created_at timestamptz not null default now(),
  unique (hotel_id, endpoint)
);
create table if not exists push_events (
  id         bigserial primary key,
  hotel_id   uuid not null references hotels(id) on delete cascade,
  kind       text not null check (kind in ('booking', 'request', 'chat', 'payment', 'test')),
  sub        text,                                     -- for bookings: booked | checked_in | checked_out
  booking_id uuid,                                     -- for bookings; no foreign key, a line may outlive a deleted booking
  target     bigint,                                   -- a test goes to this one subscription
  title      text,
  body       text,
  url        text,
  managers   boolean not null default false,           -- only for managers and up
  actor      text,                                     -- the staff login that caused it; they are not told
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  sent_at    timestamptz,
  tries      int not null default 0
);
create index if not exists push_events_waiting on push_events (id) where sent_at is null;

alter table push_subscriptions enable row level security;
alter table push_events enable row level security;
revoke all on push_subscriptions, push_events from anon, authenticated;
grant all on push_subscriptions, push_events to service_role;
grant usage, select on sequence push_subscriptions_id_seq, push_events_id_seq to service_role;

-- ---------------------------------------------------------------- what the dashboard calls
-- Only the browsers' own push services are accepted: the sender posts to this address, so it must not be anyone's choice of server.
create or replace function push_endpoint_ok(p text) returns boolean language sql immutable as $$
  select coalesce(length(p) <= 1000 and p ~ '^https://(fcm\.googleapis\.com|[a-z0-9-]+\.push\.services\.mozilla\.com|updates\.push\.services\.mozilla\.com|[a-z0-9.-]+\.notify\.windows\.com|web\.push\.apple\.com)/', false)
$$;

create or replace function push_save(p_hotel uuid, p_endpoint text, p_p256dh text, p_auth text, p_kinds text[], p_device text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_kinds text[];
begin
  if not is_hotel_staff(p_hotel) or jwt_email() = '' then return jsonb_build_object('ok', false, 'reason', 'denied'); end if;
  if not push_endpoint_ok(p_endpoint) or coalesce(length(p_p256dh), 0) not between 20 and 200 or coalesce(length(p_auth), 0) not between 8 and 100 then
    return jsonb_build_object('ok', false, 'reason', 'device');
  end if;
  v_kinds := array(select distinct k from unnest(coalesce(p_kinds, '{}')) k where k in ('booking', 'request', 'chat', 'payment'));
  if cardinality(v_kinds) = 0 then return jsonb_build_object('ok', false, 'reason', 'kinds'); end if;
  insert into push_subscriptions (hotel_id, email, endpoint, p256dh, auth, kinds, device)
  values (p_hotel, jwt_email(), p_endpoint, p_p256dh, p_auth, v_kinds, left(p_device, 60))
  on conflict (hotel_id, endpoint) do update set email = excluded.email, p256dh = excluded.p256dh, auth = excluded.auth,
    kinds = excluded.kinds, device = excluded.device;
  delete from push_subscriptions where id in (          -- at most 10 devices a person at one hotel: the oldest go
    select id from push_subscriptions where hotel_id = p_hotel and email = jwt_email() order by created_at desc, id desc offset 10);
  return jsonb_build_object('ok', true);
end $$;

-- what this device has chosen for this hotel; null = not switched on
create or replace function push_get(p_hotel uuid, p_endpoint text) returns jsonb
language sql stable security definer set search_path = public as $$
  select to_jsonb(s.kinds) from push_subscriptions s
  where is_hotel_staff(p_hotel) and s.hotel_id = p_hotel and s.endpoint = p_endpoint and s.email = jwt_email()
$$;

-- off for this hotel, or (p_hotel null) for every hotel this login switched it on for: used at sign-out
create or replace function push_forget(p_endpoint text, p_hotel uuid default null) returns void
language sql security definer set search_path = public as $$
  delete from push_subscriptions where endpoint = p_endpoint and email = jwt_email() and jwt_email() <> ''
    and (p_hotel is null or hotel_id = p_hotel)
$$;

create or replace function push_test(p_hotel uuid, p_endpoint text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  if not is_hotel_staff(p_hotel) then return jsonb_build_object('ok', false, 'reason', 'denied'); end if;
  select id into v_id from push_subscriptions where hotel_id = p_hotel and endpoint = p_endpoint and email = jwt_email();
  if v_id is null then return jsonb_build_object('ok', false, 'reason', 'off'); end if;
  if (select count(*) from push_events where target = v_id and created_at > now() - interval '1 minute') >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'wait');
  end if;
  insert into push_events (hotel_id, kind, target, title, body, url)
  values (p_hotel, 'test', v_id, 'Alejo test', 'Notifications work on this device.', '/app/index.html');
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------- the triggers
create or replace function push_wanted(p_hotel uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from push_subscriptions where hotel_id = p_hotel)
$$;

create or replace function push_on_booking() returns trigger language plpgsql security definer set search_path = public as $$
declare k text; who text := nullif(jwt_email(), '');
begin
  begin
    if not push_wanted(new.hotel_id) then return null; end if;
    if tg_op = 'INSERT' then
      k := 'booked';
    elsif new.status is distinct from old.status then
      if new.status = 'checked_in' and old.status = 'booked' then
        k := 'checked_in';
      elsif new.status = 'checked_out' and old.status = 'checked_in' then
        -- the nightly scheduler closing a forgotten stay is not news for a phone in the night
        if who is not null or new.check_out >= (now() at time zone hotel_tz(new.hotel_id))::date then k := 'checked_out'; end if;
      end if;
    end if;
    if k is not null then
      insert into push_events (hotel_id, kind, sub, booking_id, url, actor) values (new.hotel_id, 'booking', k, new.id, '/app/bookings.html', who);
    end if;
  exception when others then
    null;
  end;
  return null;
end $$;
drop trigger if exists push_booking_ins on bookings;
create trigger push_booking_ins after insert on bookings for each row execute function push_on_booking();
drop trigger if exists push_booking_upd on bookings;
create trigger push_booking_upd after update of status on bookings for each row execute function push_on_booking();

-- words for a lock screen: one line, no phone numbers
create or replace function push_words(p text) returns text language sql immutable as $$
  select left(btrim(regexp_replace(regexp_replace(coalesce(p, ''), '\+?\d[\d ()-]{8,}\d', '(number in Alejo)', 'g'), '\s+', ' ', 'g')), 160)
$$;

create or replace function push_on_escalation() returns trigger language plpgsql security definer set search_path = public as $$
declare v_kind text := 'request'; v_title text; v_body text; v_url text := '/app/inbox.html';
begin
  begin
    if not push_wanted(new.hotel_id) or new.status <> 'open' then return null; end if;
    if new.question like 'PAID BUT NOT BOOKED:%' then
      v_kind := 'payment'; v_title := 'Paid but not booked'; v_body := push_words(substr(new.question, 22));
    elsif new.question like 'Website chat: %' then
      v_kind := 'chat';
      v_title := case when new.kind = 'emergency' then '🚨 Emergency on the website chat' else 'Website visitor wants a callback' end;
      v_body := push_words(concat_ws(': ', nullif(new.caller_name, ''), substr(new.question, 15)));
    else
      v_title := case new.kind when 'emergency' then '🚨 Emergency' when 'complaint' then 'Guest complaint'
                               when 'request' then 'Guest request' else 'A guest needs an answer' end;
      v_body := push_words(new.question);
    end if;
    insert into push_events (hotel_id, kind, title, body, url, actor)
    values (new.hotel_id, v_kind, v_title, v_body, v_url, nullif(jwt_email(), ''));
  exception when others then
    null;
  end;
  return null;
end $$;
drop trigger if exists push_escalation on escalations;
create trigger push_escalation after insert on escalations for each row execute function push_on_escalation();

create or replace function push_on_web_chat() returns trigger language plpgsql security definer set search_path = public as $$
begin
  begin
    if new.outcome = 'unanswered' and push_wanted(new.hotel_id)
       and not exists (select 1 from web_chats c where c.hotel_id = new.hotel_id and c.convo = new.convo and c.outcome = 'unanswered'
                       and c.id < new.id and c.at > new.at - interval '30 minutes') then      -- one per chat, not one per message
      insert into push_events (hotel_id, kind, title, body, url, managers)
      values (new.hotel_id, 'chat', 'Website chat: question not answered', push_words(new.question), '/app/enquiries.html', true);
    end if;
  exception when others then
    null;
  end;
  return null;
end $$;
drop trigger if exists push_web_chat on web_chats;
create trigger push_web_chat after insert on web_chats for each row execute function push_on_web_chat();

create or replace function push_on_payment() returns trigger language plpgsql security definer set search_path = public as $$
begin
  begin
    if new.state = 'recorded' and old.state is distinct from 'recorded' and push_wanted(new.hotel_id) then
      insert into push_events (hotel_id, kind, title, body, url)
      values (new.hotel_id, 'payment', 'Website payment received',
              act_money(new.amount) || coalesce(' from ' || push_words(new.payer_name), '') || '. It is recorded on the booking.', '/app/bookings.html');
    end if;
  exception when others then
    null;
  end;
  return null;
end $$;
drop trigger if exists push_payment on flw_payments;
create trigger push_payment after update of state on flw_payments for each row execute function push_on_payment();

-- ---------------------------------------------------------------- what the edge function calls
-- The waiting lines (older than an hour are stale and dropped) and the devices of those hotels whose owner is still allowed in.
create or replace function claim_push_events(p_limit int default 200) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_events jsonb; v_subs jsonb; v_hotels uuid[];
begin
  update push_events set sent_at = now() where sent_at is null and created_at < now() - interval '1 hour';
  with pick as (
    select id from push_events
    where sent_at is null and tries < 3 and (claimed_at is null or claimed_at < now() - interval '2 minutes')
    order by id limit greatest(1, least(coalesce(p_limit, 200), 500)) for update skip locked
  ), mark as (
    update push_events e set claimed_at = now(), tries = e.tries + 1 from pick where e.id = pick.id returning e.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', m.id, 'hotel_id', m.hotel_id, 'kind', m.kind, 'sub', m.sub, 'booking_id', m.booking_id, 'target', m.target,
      'title', m.title, 'body', m.body, 'url', m.url, 'managers', m.managers, 'actor', m.actor,
      'booking', case when b.id is null then null else jsonb_build_object(
          'group_id', coalesce(b.group_id::text, b.web_ref), 'guest', g.name, 'room_type', b.room_type, 'room_number', b.room_number,
          'check_in', b.check_in, 'check_out', b.check_out, 'source', b.source) end
    ) order by m.id), '[]'::jsonb), coalesce(array_agg(distinct m.hotel_id), '{}') into v_events, v_hotels
  from mark m
  left join bookings b on b.id = m.booking_id
  left join guests g on g.id = b.guest_id;

  select coalesce(jsonb_agg(jsonb_build_object(
      'id', s.id, 'hotel_id', s.hotel_id, 'email', s.email, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth, 'kinds', s.kinds,
      'manager', (a.email is not null or st.role in ('manager', 'owner', 'admin')),
      'hotel_name', case when (select count(*) from push_subscriptions x where x.endpoint = s.endpoint) > 1 then h.name end
    )), '[]'::jsonb) into v_subs
  from push_subscriptions s
  join hotels h on h.id = s.hotel_id and h.active
  left join staff_users st on st.hotel_id = s.hotel_id and lower(st.email) = s.email
  left join platform_admins a on a.email = s.email
  where s.hotel_id = any(v_hotels) and (st.email is not null or a.email is not null);
  return jsonb_build_object('events', v_events, 'subs', v_subs);
end $$;

-- sent lines are closed; devices the push service says are gone are removed
create or replace function finish_push_events(p_ids bigint[], p_gone bigint[] default '{}') returns void
language sql security definer set search_path = public as $$
  update push_events set sent_at = now() where id = any(p_ids);
  delete from push_subscriptions where endpoint in (select endpoint from push_subscriptions where id = any(p_gone));
$$;

create or replace function flush_push() returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from push_events where sent_at is null and tries < 3 and (claimed_at is null or claimed_at < now() - interval '2 minutes')) then
    perform net.http_post(url := 'https://uavlejanscnsvjdxfslh.supabase.co/functions/v1/push-send',
                          headers := '{"content-type": "application/json"}'::jsonb, body := '{}'::jsonb, timeout_milliseconds := 20000);
  end if;
end $$;

-- ---------------------------------------------------------------- who may call what
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig, p.proname from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('push_save', 'push_get', 'push_forget', 'push_test', 'push_wanted', 'push_endpoint_ok', 'push_words',
                             'push_on_booking', 'push_on_escalation', 'push_on_web_chat', 'push_on_payment',
                             'claim_push_events', 'finish_push_events', 'flush_push') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
    if r.proname in ('push_save', 'push_get', 'push_forget', 'push_test') then
      execute format('grant execute on function %s to authenticated', r.sig);
    end if;
  end loop;
end $$;

create extension if not exists pg_cron;
select cron.schedule('push-flush', '10 seconds', 'select public.flush_push()');
select cron.schedule('push-clean', '52 2 * * *', $$delete from public.push_events where created_at < now() - interval '3 days'$$);
