-- A hotel's own website: its chat window and its booking form (run after 039; safe to re-run).
--
-- The website keeps taking bookings exactly as before. It also sends a copy to the `web-guest` edge function, which calls
-- website_book. The copy becomes ordinary bookings (source 'online') plus one Inbox item, so staff see it and confirm the money.
-- Nothing here marks a booking paid: the website cannot prove a payment.
--
-- Only the edge function (service role) can read or call any of this.

create table if not exists web_channels (
  hotel_id         uuid primary key references hotels(id) on delete cascade,
  origins          text[]  not null default '{}',   -- the website addresses allowed to open the chat
  chat_enabled     boolean not null default false,
  booking_key_hash text,                            -- sha256 (hex) of the key the website's server sends; the key itself is never stored
  room_map         jsonb   not null default '{}',   -- website room id -> {"type": room type in Alejo, "rate": price the website shows}
  booking_url      text,
  updated_at       timestamptz not null default now()
);

create table if not exists web_bookings (           -- one row per website reference: a repeat (page refresh, retry) changes nothing
  hotel_id   uuid  not null references hotels(id) on delete cascade,
  reference  text  not null,
  payload    jsonb not null,
  result     jsonb not null,
  created_at timestamptz not null default now(),
  primary key (hotel_id, reference)
);

create table if not exists web_hits (               -- for rate limits; `who` is a hash, never an address
  id       bigserial primary key,
  hotel_id uuid not null references hotels(id) on delete cascade,
  kind     text not null,
  who      text not null,
  at       timestamptz not null default now()
);
create index if not exists web_hits_recent on web_hits (hotel_id, kind, at);

-- Rooms set aside for a website guest who is paying right now. They only count against OTHER website visitors: the front desk,
-- Telegram and phone are never blocked by someone who may give up. They expire by themselves.
create table if not exists web_holds (
  id         bigserial primary key,
  hotel_id   uuid not null references hotels(id) on delete cascade,
  token      text not null,                     -- one browser tab
  who        text not null,                     -- hashed address, to stop one visitor holding the hotel
  phone      text,                              -- last 10 digits: the booking that follows releases the hold
  room_type  text not null,
  qty        int  not null check (qty between 1 and 10),
  check_in   date not null,
  check_out  date not null,
  expires_at timestamptz not null
);
create index if not exists web_holds_live on web_holds (hotel_id, room_type, expires_at);

alter table web_channels enable row level security;
alter table web_bookings enable row level security;
alter table web_hits     enable row level security;
alter table web_holds    enable row level security;
revoke all on web_channels, web_bookings, web_hits, web_holds from anon, authenticated;

-- How many of one room type the website may offer for a stay: the real count, less other visitors' holds and any rooms kept back.
-- The booking form and the chat both use this, so they never disagree.
create or replace function web_free(p_hotel uuid, p_type text, p_check_in date, p_check_out date, p_token text, p_keep int)
returns int language sql stable as $$
  select greatest(min(rooms_free(p_hotel, p_type, d::date, d::date + 1)
             - coalesce((select sum(h.qty) from web_holds h where h.hotel_id = p_hotel and h.room_type = p_type
                          and h.expires_at >= now() and h.token is distinct from p_token
                          and d::date >= h.check_in and d::date < h.check_out), 0))::int - coalesce(p_keep, 0), 0)
  from generate_series(p_check_in::timestamp, p_check_out::timestamp - interval '1 day', interval '1 day') d
$$;

-- the chat's list of rooms for some dates (same shape as room_availability)
create or replace function web_availability(p_hotel uuid, p_check_in date, p_check_out date, p_token text default '')
returns table(room_type text, available_rooms int, nightly_rate numeric) language sql stable as $$
  select rt.name, web_free(p_hotel, rt.name, p_check_in, p_check_out, coalesce(p_token, ''),
           (select max(case when (m.value ->> 'keep') ~ '^\d{1,3}$' then (m.value ->> 'keep')::int else 0 end)
              from web_channels c, jsonb_each(c.room_map) m where c.hotel_id = p_hotel and lower(m.value ->> 'type') = lower(rt.name))),
         rt.nightly_rate
  from room_types rt
  where rt.hotel_id = p_hotel and rt.active and p_check_out > p_check_in
  order by rt.nightly_rate nulls last, rt.name
$$;

-- Before the guest pays: which of the chosen rooms cannot be had? With p_hold, and if all are free, set them aside.
-- room_map may give a website room "keep": N, rooms the website never sells (a cushion for walk-ins not yet typed in).
create or replace function web_check(p_hotel uuid, p_token text, p_who text, p_check_in date, p_check_out date, p_rooms jsonb,
                                     p_hold boolean default false, p_phone text default null, p_minutes int default 20)
returns jsonb language plpgsql as $$
declare
  v_ch     web_channels%rowtype;
  v_token  text := left(coalesce(p_token, ''), 64);
  v_today  date := (now() at time zone hotel_tz(p_hotel))::date;
  v_line   jsonb;
  v_id     text;
  v_map    jsonb;
  v_qty    int;
  v_type   text;
  v_wanted jsonb := '{}';                       -- room type -> {"qty", "keep", "ids"}
  v_free   int;
  v_full   jsonb := '[]';
  v_total  int := 0;
  v_held   boolean := false;
begin
  select * into v_ch from web_channels where hotel_id = p_hotel;
  if not found then return jsonb_build_object('ok', false); end if;
  delete from web_holds where hotel_id = p_hotel and (expires_at < now() or (v_token <> '' and token = v_token));   -- a new choice replaces the old hold
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in or p_check_in < v_today or p_check_out - p_check_in > 30
     or jsonb_typeof(p_rooms) is distinct from 'array' then
    return jsonb_build_object('ok', true, 'full', v_full, 'held', false);
  end if;

  for v_line in select * from jsonb_array_elements(p_rooms) limit 20 loop
    v_id := left(coalesce(v_line ->> 'id', ''), 20);
    v_map := v_ch.room_map -> v_id;
    v_qty := case when (v_line ->> 'qty') ~ '^\d{1,2}$' then (v_line ->> 'qty')::int else 0 end;
    if v_qty = 0 or v_map is null then continue; end if;      -- a room we cannot match is left alone; the booking copy flags it
    select name into v_type from room_types where hotel_id = p_hotel and active and lower(name) = lower(v_map ->> 'type');
    if v_type is null then continue; end if;
    v_wanted := jsonb_set(v_wanted, array[v_type], jsonb_build_object(
      'qty',  coalesce((v_wanted -> v_type ->> 'qty')::int, 0) + v_qty,
      'keep', greatest(coalesce((v_wanted -> v_type ->> 'keep')::int, 0), case when (v_map ->> 'keep') ~ '^\d{1,3}$' then (v_map ->> 'keep')::int else 0 end),
      'ids',  coalesce(v_wanted -> v_type -> 'ids', '[]'::jsonb) || to_jsonb(v_id)));
  end loop;

  for v_type in select k from jsonb_object_keys(v_wanted) k order by k loop
    perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_type));   -- so two visitors cannot both take the last one
    v_qty := (v_wanted -> v_type ->> 'qty')::int;
    v_total := v_total + v_qty;
    v_free := web_free(p_hotel, v_type, p_check_in, p_check_out, v_token, (v_wanted -> v_type ->> 'keep')::int);
    if v_qty > v_free then
      v_full := v_full || jsonb_build_object('ids', v_wanted -> v_type -> 'ids', 'free', greatest(v_free, 0), 'wanted', v_qty);
    end if;
  end loop;

  -- hold only a free, modest request; past these limits the guest is still let through, just without a hold
  if p_hold and v_token <> '' and v_total between 1 and 10 and jsonb_array_length(v_full) = 0
     and (select count(distinct token) from web_holds where hotel_id = p_hotel and who = p_who) < 3
     and (select coalesce(sum(qty), 0) from web_holds where hotel_id = p_hotel) + v_total <= 20 then
    insert into web_holds (hotel_id, token, who, phone, room_type, qty, check_in, check_out, expires_at)
    select p_hotel, v_token, coalesce(p_who, ''), nullif(right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10), ''),
           k, (v_wanted -> k ->> 'qty')::int, p_check_in, p_check_out, now() + make_interval(mins => least(greatest(p_minutes, 1), 45))
      from jsonb_object_keys(v_wanted) k;
    v_held := true;
  end if;
  return jsonb_build_object('ok', true, 'full', v_full, 'held', v_held);
end
$$;

-- true and counted, or false when this visitor (or the whole hotel) has had enough for now
create or replace function web_allow(p_hotel uuid, p_kind text, p_who text, p_per_who int, p_per_hotel int, p_minutes int)
returns boolean language plpgsql as $$
declare
  v_since timestamptz := now() - make_interval(mins => p_minutes);
begin
  perform pg_advisory_xact_lock(hashtext('web:' || p_hotel::text || ':' || p_kind));
  delete from web_hits where hotel_id = p_hotel and kind = p_kind and at < now() - interval '2 days';
  if (select count(*) from web_hits where hotel_id = p_hotel and kind = p_kind and who = p_who and at > v_since) >= p_per_who
     or (select count(*) from web_hits where hotel_id = p_hotel and kind = p_kind and at > v_since) >= p_per_hotel then
    return false;
  end if;
  insert into web_hits (hotel_id, kind, who) values (p_hotel, p_kind, p_who);
  return true;
end
$$;

create or replace function website_book(
  p_hotel uuid, p_ref text, p_name text, p_phone text, p_email text, p_check_in date, p_check_out date,
  p_rooms jsonb, p_pay text, p_guests text default null, p_special text default null, p_proof text default null)
returns jsonb language plpgsql as $$
declare
  v_ch      web_channels%rowtype;
  v_ref     text := left(trim(coalesce(p_ref, '')), 80);
  v_name    text := left(trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 80);
  v_phone   text := left(trim(coalesce(p_phone, '')), 30);
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
  v_reason  text;
  v_line    jsonb;
  v_map     jsonb;
  v_qty     int;
  v_total_q int := 0;
  v_wanted  jsonb := '{}';                       -- room type -> {"qty": n, "rate": r}
  v_unknown text[] := '{}';
  v_type    text;
  v_rate    numeric;
  v_nights  int;
  v_money   numeric := 0;
  v_rooms   text[] := '{}';
  v_guest   uuid;
  v_ids     jsonb := '[]';
  v_new     uuid;
  v_text    text;
  v_when    text;
  v_pay     text;
  v_esc     uuid;
  v_result  jsonb;
  i         int;
begin
  select * into v_ch from web_channels where hotel_id = p_hotel;
  if not found or not exists (select 1 from hotels where id = p_hotel and active) then
    return jsonb_build_object('ok', false, 'reason', 'hotel');
  end if;
  if v_ref = '' or v_name = '' or length(v_digits) < 7 or jsonb_typeof(p_rooms) is distinct from 'array' then
    return jsonb_build_object('ok', false, 'reason', 'details');
  end if;

  perform pg_advisory_xact_lock(hashtext('webref:' || p_hotel::text || ':' || v_ref));
  select result into v_result from web_bookings where hotel_id = p_hotel and reference = v_ref;
  if found then
    return v_result || jsonb_build_object('duplicate', true);
  end if;

  delete from web_holds where hotel_id = p_hotel and phone = v_digits;   -- the guest's own hold has done its job
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in or p_check_in < v_today or p_check_out - p_check_in > 30 then
    v_reason := 'dates';
  end if;
  v_nights := greatest(coalesce(p_check_out - p_check_in, 0), 0);

  -- which room types, how many of each, at the price the website showed (from our own map, never from the request)
  for v_line in select * from jsonb_array_elements(p_rooms) limit 20 loop
    v_map := v_ch.room_map -> coalesce(v_line ->> 'id', '');
    v_qty := case when (v_line ->> 'qty') ~ '^\d{1,3}$' then (v_line ->> 'qty')::int else 0 end;
    if v_qty = 0 then continue; end if;
    v_total_q := v_total_q + v_qty;
    select name, coalesce((v_map ->> 'rate')::numeric, nightly_rate) into v_type, v_rate
      from room_types where hotel_id = p_hotel and active and lower(name) = lower(v_map ->> 'type');
    if v_map is null or v_type is null then
      v_unknown := v_unknown || (v_qty || ' x website room ' || left(coalesce(v_line ->> 'id', '?'), 20));
      continue;
    end if;
    v_wanted := jsonb_set(v_wanted, array[v_type], jsonb_build_object('qty', coalesce((v_wanted -> v_type ->> 'qty')::int, 0) + v_qty, 'rate', v_rate));
  end loop;

  if v_reason is null and cardinality(v_unknown) > 0 then v_reason := 'room_type'; end if;
  if v_reason is null and (v_total_q < 1 or v_total_q > 10) then v_reason := 'quantity'; end if;
  -- one phone number cannot quietly hold the whole hotel
  if v_reason is null and (select count(*) from bookings b join guests g on g.id = b.guest_id
                            where b.hotel_id = p_hotel and b.source = 'online' and b.status = 'booked' and b.check_out > v_today
                              and right(regexp_replace(coalesce(g.phone, ''), '\D', '', 'g'), 10) = v_digits) + v_total_q > 10 then
    v_reason := 'limit';
  end if;

  for v_type in select k from jsonb_object_keys(v_wanted) k order by k loop      -- same order every time, so two bookings never deadlock
    v_qty := (v_wanted -> v_type ->> 'qty')::int;
    v_rate := (v_wanted -> v_type ->> 'rate')::numeric;
    v_rooms := v_rooms || (v_qty || ' x ' || v_type);
    v_money := v_money + coalesce(v_rate, 0) * v_qty * v_nights;
    if v_reason is null then
      perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_type));   -- same lock as every other way of booking
      if rooms_free(p_hotel, v_type, p_check_in, p_check_out) < v_qty then v_reason := 'sold_out'; end if;
    end if;
  end loop;

  if v_reason is null then
    select id into v_guest from guests where hotel_id = p_hotel and phone like '%' || v_digits order by created_at limit 1;
    if not found then
      insert into guests (hotel_id, name, phone, email)
      values (p_hotel, v_name, v_phone, nullif(left(trim(coalesce(p_email, '')), 120), '')) returning id into v_guest;
    end if;
    for v_type in select k from jsonb_object_keys(v_wanted) k order by k loop
      for i in 1 .. (v_wanted -> v_type ->> 'qty')::int loop
        insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, nightly_rate)
        values (p_hotel, v_guest, v_type, p_check_in, p_check_out, 'online', (v_wanted -> v_type ->> 'rate')::numeric)
        returning id into v_new;
        v_ids := v_ids || jsonb_build_object('id', v_new, 'ref', upper(left(v_new::text, 8)), 'room_type', v_type);
      end loop;
    end loop;
  end if;

  v_when := coalesce(to_char(p_check_in, 'Dy FMDD Mon'), '?') || ' to ' || coalesce(to_char(p_check_out, 'Dy FMDD Mon'), '?')
            || ' (' || v_nights || case when v_nights = 1 then ' night)' else ' nights)' end;
  v_pay := case p_pay
             when 'bank_transfer' then 'Bank transfer, NOT yet confirmed. Check the receipt'
                  || coalesce(': ' || nullif(left(p_proof, 400), ''), ' in your email') || '.'
             when 'flutterwave' then 'The website says it was paid online (Flutterwave). NOT yet confirmed: check it in Flutterwave.'
             else 'Payment not stated.' end;
  v_text := case when v_reason is null then 'Website booking: '
                 else 'WEBSITE BOOKING NOT ENTERED (' || case v_reason
                        when 'sold_out' then 'not enough rooms free'
                        when 'dates' then 'the dates are not possible'
                        when 'room_type' then 'a room on the website is not matched to one in Alejo'
                        when 'quantity' then 'too many or no rooms chosen'
                        when 'limit' then 'this phone number already has many website bookings'
                        else v_reason end || '). Call the guest: ' end
            || coalesce(nullif(array_to_string(v_rooms || v_unknown, ', '), ''), 'no room chosen') || ', ' || v_when
            || case when v_money > 0 then ', N' || to_char(v_money, 'FM999,999,999') else '' end || '. '
            || v_name || ', ' || v_phone || '. ' || v_pay || ' Website ref ' || v_ref || '.'
            || coalesce(' Guests: ' || nullif(left(trim(p_guests), 10), '') || '.', '')
            || coalesce(' Asked: ' || nullif(nullif(left(trim(p_special), 300), ''), 'None'), '')
            || case when v_reason is null and p_pay in ('bank_transfer', 'flutterwave') then ' Once the money is confirmed, record the payment on the booking.' else '' end;

  insert into escalations (hotel_id, booking_id, guest_id, question, kind, category, caller_name, caller_phone)
  values (p_hotel, (v_ids -> 0 ->> 'id')::uuid, v_guest, v_text, 'request', 'booking', v_name, v_phone)
  returning id into v_esc;

  v_result := jsonb_build_object('ok', true, 'booked', v_reason is null, 'reason', v_reason, 'bookings', v_ids,
                                 'escalation_id', v_esc, 'alert', v_text);
  insert into web_bookings (hotel_id, reference, payload, result)
  values (p_hotel, v_ref, jsonb_build_object('name', v_name, 'phone', v_phone, 'email', left(p_email, 120), 'check_in', p_check_in,
          'check_out', p_check_out, 'rooms', p_rooms, 'pay', p_pay, 'proof', left(p_proof, 400)), v_result);
  return v_result;
end
$$;

revoke all on function web_allow(uuid, text, text, int, int, int) from public, anon, authenticated;
revoke all on function website_book(uuid, text, text, text, text, date, date, jsonb, text, text, text, text) from public, anon, authenticated;
grant execute on function web_allow(uuid, text, text, int, int, int) to service_role;
grant execute on function website_book(uuid, text, text, text, text, date, date, jsonb, text, text, text, text) to service_role;
revoke all on function web_free(uuid, text, date, date, text, int) from public, anon, authenticated;
revoke all on function web_availability(uuid, date, date, text) from public, anon, authenticated;
grant execute on function web_free(uuid, text, date, date, text, int) to service_role;
grant execute on function web_availability(uuid, date, date, text) to service_role;
revoke all on function web_check(uuid, text, text, date, date, jsonb, boolean, text, int) from public, anon, authenticated;
grant execute on function web_check(uuid, text, text, date, date, jsonb, boolean, text, int) to service_role;
grant all on web_channels, web_bookings, web_hits, web_holds to service_role;
grant usage on sequence web_hits_id_seq, web_holds_id_seq to service_role;
