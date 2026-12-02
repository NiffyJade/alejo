-- Discounts (run after 035; safe to re-run).
--
-- The front desk types a discount rate (a percentage) and Alejo does the sums. Each booking keeps its list price (nightly_rate, sql/029)
-- and its discount_percent; net_rate is the price a night after the discount, in whole naira, and EVERYTHING that totals a stay uses it:
-- the stay's total and balance on the dashboard, Earnings (room sales are the discounted price; "discounts" says how much was given
-- away), and the daily summary. A stay whose payments reach the discounted total is simply paid in full.
--   * Front desk can give any discount unless the hotel sets DISCOUNT_STAFF_MAX_PERCENT (Settings > Discounts); managers and the
--     owner are never limited by it.
--   * Who gave a discount, and why, is kept on the booking (discount_by, discount_reason) and appears in the activity log.
--   * staff_create_booking also takes p_guest_id, so a returning guest chosen from the guest search is booked without retyping.
--   * The daily summary now uses the price each stay was booked at (it used today's room rate).

alter table bookings add column if not exists discount_percent numeric(5,2) not null default 0;
alter table bookings add column if not exists discount_reason  text;
alter table bookings add column if not exists discount_by      text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'bookings_discount_percent_check') then
    alter table bookings add constraint bookings_discount_percent_check check (discount_percent >= 0 and discount_percent <= 100);
  end if;
end $$;
-- the price a night after the discount, whole naira (null when a booking has no price)
alter table bookings add column if not exists net_rate numeric(12,2)
  generated always as (round(nightly_rate * (1 - discount_percent / 100))) stored;

-- ---------------------------------------------------------------- Earnings and the daily summary use the discounted price
create or replace function earnings_totals(p_hotel uuid, p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public as $$
  with tz as (select hotel_tz(p_hotel) as z),
  nights as (
    select b.id, coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0) as rate, coalesce(b.nightly_rate, rt.nightly_rate, 0) as list_rate
    from bookings b
    left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type
    cross join lateral generate_series(greatest(b.check_in, p_from), least(b.check_out - 1, p_to), interval '1 day') d
    where b.hotel_id = p_hotel and b.status <> 'cancelled' and b.check_in <= p_to and b.check_out > p_from
  ),
  pays as (
    select p.amount from booking_payments p, tz where p.hotel_id = p_hotel and (p.created_at at time zone tz.z)::date between p_from and p_to
    union all
    select p.amount from service_payments p, tz where p.hotel_id = p_hotel and (p.created_at at time zone tz.z)::date between p_from and p_to
  )
  select jsonb_build_object(
    'received',       (select coalesce(sum(amount), 0) from pays),
    'refunds',        (select coalesce(-sum(amount), 0) from pays where amount < 0),
    'payments',       (select count(*) from pays where amount > 0),
    'rooms_value',    (select coalesce(sum(rate), 0) from nights),
    'discounts',      (select coalesce(sum(list_rate - rate), 0) from nights),
    'nights_sold',    (select count(*) from nights),
    'stays',          (select count(distinct id) from nights),
    'services_value', (select coalesce(sum(s.amount), 0) from service_bookings s
                        where s.hotel_id = p_hotel and s.status = 'booked' and s.starts_on between p_from and p_to),
    'room_nights',    (select coalesce(sum(total_rooms), 0) from room_types where hotel_id = p_hotel and active) * (p_to - p_from + 1))
$$;

create or replace function earnings_report(p_hotel uuid, p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_tz    text := hotel_tz(p_hotel);
  v_today date := (now() at time zone hotel_tz(p_hotel))::date;
  v_len   int;
  v_out   jsonb;
begin
  if not can_see_earnings(p_hotel) then
    raise exception 'Earnings are for the owner. Ask the owner if you need to see them.' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'Choose a start date on or before the end date.' using errcode = '22023';
  end if;
  v_len := p_to - p_from + 1;
  if v_len > 400 then
    raise exception 'Choose a period of 400 days or less.' using errcode = '22023';
  end if;

  with
  days as (select d::date as day from generate_series(p_from, p_to, interval '1 day') d),
  nights as (
    select b.id, b.room_type, coalesce(nullif(b.source, ''), 'other') as source, d::date as night, coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0) as rate
    from bookings b
    left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type
    cross join lateral generate_series(greatest(b.check_in, p_from), least(b.check_out - 1, p_to), interval '1 day') d
    where b.hotel_id = p_hotel and b.status <> 'cancelled' and b.check_in <= p_to and b.check_out > p_from
  ),
  pays as (
    select p.amount, (p.created_at at time zone v_tz)::date as day, lower(coalesce(nullif(trim(p.method), ''), 'not recorded')) as method, 'room' as kind
    from booking_payments p where p.hotel_id = p_hotel and (p.created_at at time zone v_tz)::date between p_from and p_to
    union all
    select p.amount, (p.created_at at time zone v_tz)::date, lower(coalesce(nullif(trim(p.method), ''), 'not recorded')), 'service'
    from service_payments p where p.hotel_id = p_hotel and (p.created_at at time zone v_tz)::date between p_from and p_to
  ),
  svc as (
    select s.amount, s.starts_on as day, hs.name
    from service_bookings s join hotel_services hs on hs.id = s.service_id and hs.hotel_id = s.hotel_id
    where s.hotel_id = p_hotel and s.status = 'booked' and s.starts_on between p_from and p_to
  ),
  -- money still owed: stays that have started (whole stay at today's rate, less what was paid) and services that have started
  stay_owed as (
    select b.id, g.name, b.room_type, b.check_in, b.check_out, b.status,
           (b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0)
             - coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0) as owed
    from bookings b
    join guests g on g.id = b.guest_id
    left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type
    where b.hotel_id = p_hotel and b.status <> 'cancelled' and b.check_in <= v_today
  ),
  svc_owed as (
    select s.id, s.customer_name as name, hs.name as service, s.starts_on, s.amount - s.paid as owed
    from service_bookings s join hotel_services hs on hs.id = s.service_id and hs.hotel_id = s.hotel_id
    where s.hotel_id = p_hotel and s.status = 'booked' and s.starts_on <= v_today
  ),
  owed_all as (
    select 'stay' as kind, name, room_type as what, check_out as until, owed from stay_owed where owed > 0
    union all
    select 'service', name, service, starts_on, owed from svc_owed where owed > 0
  )
  select jsonb_build_object(
    'from', p_from, 'to', p_to, 'days', v_len, 'today', v_today, 'timezone', v_tz,
    'rooms_on_sale', (select coalesce(sum(total_rooms), 0) from room_types where hotel_id = p_hotel and active),
    'totals',   earnings_totals(p_hotel, p_from, p_to),
    'previous', earnings_totals(p_hotel, p_from - v_len, p_from - 1) || jsonb_build_object('from', p_from - v_len, 'to', p_from - 1),
    'series', (select coalesce(jsonb_agg(jsonb_build_object(
                 'd', dd.day,
                 'received', coalesce((select sum(amount) from pays where pays.day = dd.day), 0),
                 'rooms',    coalesce((select sum(rate) from nights where nights.night = dd.day), 0),
                 'services', coalesce((select sum(amount) from svc where svc.day = dd.day), 0),
                 'nights',   (select count(*) from nights where nights.night = dd.day)) order by dd.day), '[]'::jsonb)
               from days dd),
    'by_method', (select coalesce(jsonb_agg(jsonb_build_object('name', method, 'amount', amt, 'count', n) order by amt desc), '[]'::jsonb)
                  from (select method, sum(amount) as amt, count(*) filter (where amount > 0) as n from pays group by method) m),
    'by_source', (select coalesce(jsonb_agg(jsonb_build_object('name', source, 'amount', amt, 'nights', n) order by amt desc), '[]'::jsonb)
                  from (select source, sum(rate) as amt, count(*) as n from nights group by source) s),
    'by_room_type', (select coalesce(jsonb_agg(jsonb_build_object('name', room_type, 'amount', amt, 'nights', n) order by amt desc), '[]'::jsonb)
                     from (select coalesce(room_type, 'Not set') as room_type, sum(rate) as amt, count(*) as n from nights group by 1) r),
    'by_service', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'amount', amt, 'count', n) order by amt desc), '[]'::jsonb)
                   from (select name, sum(amount) as amt, count(*) as n from svc group by name) v),
    'by_kind', jsonb_build_object(
                 'rooms',    (select coalesce(sum(amount), 0) from pays where kind = 'room'),
                 'services', (select coalesce(sum(amount), 0) from pays where kind = 'service')),
    'owed', jsonb_build_object(
              'total', (select coalesce(sum(owed), 0) from owed_all),
              'count', (select count(*) from owed_all),
              'top',   (select coalesce(jsonb_agg(to_jsonb(o) order by o.owed desc), '[]'::jsonb)
                        from (select kind, name, what, until, owed from owed_all order by owed desc limit 6) o))
  ) into v_out;
  return v_out;
end $$;

create or replace function daily_digest(p_hotel uuid) returns jsonb language plpgsql stable as $$
declare
  v_tz    text := hotel_tz(p_hotel);
  v_today date := (now() at time zone hotel_tz(p_hotel))::date;
  v_since timestamptz := now() - interval '24 hours';
  v_out   jsonb;
begin
  with stays as (
    -- every stay still to come or in progress, with what the guest still owes (nights x rate minus payments recorded)
    select b.id, b.status, b.check_in, b.check_out, b.room_type, b.room_number, g.name,
           greatest(0, (b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0)
                       - coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0)) as balance
    from bookings b join guests g on g.id = b.guest_id left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type
    where b.hotel_id = p_hotel and b.status in ('booked', 'checked_in')
  ), fresh as (
    select b.source, (b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0) as value
    from bookings b left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type
    where b.hotel_id = p_hotel and b.created_at >= v_since and b.status <> 'cancelled'
  )
  select jsonb_build_object(
    'today', v_today,
    'rooms_total', (select coalesce(sum(total_rooms), 0) from room_types where hotel_id = p_hotel and active),
    'in_house', (select count(*) from bookings where hotel_id = p_hotel and status = 'checked_in'),
    'free_tonight', coalesce((select jsonb_agg(jsonb_build_object('room_type', rt.name, 'free', rooms_free(p_hotel, rt.name, v_today, v_today + 1))
                                               order by rt.nightly_rate nulls last, rt.name) from room_types rt where rt.hotel_id = p_hotel and rt.active), '[]'::jsonb),
    'arriving', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'room_type', room_type, 'room_number', room_number, 'balance', balance) order by name)
                          from stays where status = 'booked' and check_in = v_today), '[]'::jsonb),
    'leaving', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'room_type', room_type, 'room_number', room_number, 'balance', balance) order by name)
                         from stays where status = 'checked_in' and check_out = v_today), '[]'::jsonb),
    'unpaid_count', (select count(*) from stays where balance > 0 and (status = 'checked_in' or (status = 'booked' and check_in = v_today))),
    'unpaid_sum', (select coalesce(sum(balance), 0) from stays where balance > 0 and (status = 'checked_in' or (status = 'booked' and check_in = v_today))),
    'new_bookings', (select count(*) from fresh),
    'new_value', (select coalesce(sum(value), 0) from fresh),
    'by_source', coalesce((select jsonb_object_agg(s, n) from (select coalesce(source, 'other') as s, count(*) as n from fresh group by 1) x), '{}'::jsonb),
    'cancelled', (select count(*) from bookings where hotel_id = p_hotel and cancelled_at >= v_since),
    'payments', (select coalesce(sum(amount), 0) from booking_payments where hotel_id = p_hotel and created_at >= v_since),
    'people_messaged', (select count(distinct chat_id) from messages where hotel_id = p_hotel and direction = 'in' and chat_id is not null and created_at >= v_since),
    'people_asked_rooms', (select count(distinct chat_id) from messages where hotel_id = p_hotel and direction = 'in' and chat_id is not null and intent in ('availability', 'book') and created_at >= v_since),
    'needed_person', (select count(*) from escalations where hotel_id = p_hotel and created_at >= v_since and guest_chat_id is not null and question not like 'Rated their stay%'),
    'open_items', (select count(*) from escalations where hotel_id = p_hotel and status = 'open'),
    'open_service', (select count(*) from escalations where hotel_id = p_hotel and status = 'open' and kind <> 'question'),
    'oldest_open_minutes', (select round(extract(epoch from (now() - min(created_at))) / 60) from escalations where hotel_id = p_hotel and status = 'open')
  ) into v_out;
  return v_out;
end
$$;

-- ---------------------------------------------------------------- creating a booking: a returning guest and a discount
create or replace function staff_create_booking(p_hotel uuid, p_name text, p_phone text, p_room_type text, p_check_in date, p_check_out date,
                                                p_source text default 'walk-in', p_room_number text default null, p_check_in_now boolean default false,
                                                p_paid numeric default 0, p_payment_method text default null,
                                                p_guest_id uuid default null, p_discount numeric default 0, p_discount_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_rt      room_types%rowtype;
  v_guest   guests%rowtype;
  v_booking bookings%rowtype;
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_room    text := left(nullif(trim(coalesce(p_room_number, '')), ''), 20);
  v_who     text := jwt_email();
  v_disc    numeric := coalesce(p_discount, 0);
  v_max     numeric;
  v_source  text := case when p_source in ('walk-in', 'phone', 'online', 'booking.com', 'other') then p_source else 'other' end;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  if coalesce(trim(p_name), '') = '' then return jsonb_build_object('ok', false, 'reason', 'name'); end if;
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in
     or p_check_in < v_today or p_check_out - p_check_in > 90 then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if coalesce(p_paid, 0) < 0 then return jsonb_build_object('ok', false, 'reason', 'amount'); end if;
  if v_disc < 0 or v_disc > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if v_disc > 0 and not coalesce(has_role(p_hotel, 'manager'), false) then       -- front desk may be capped (setting DISCOUNT_STAFF_MAX_PERCENT)
    select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = p_hotel and key = 'DISCOUNT_STAFF_MAX_PERCENT';
    if v_max is not null and v_disc > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
  end if;
  if p_check_in_now and p_check_in <> v_today then return jsonb_build_object('ok', false, 'reason', 'not_today'); end if;

  select * into v_rt from room_types where hotel_id = p_hotel and active and lower(name) = lower(coalesce(p_room_type, ''));
  if not found then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;

  perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_rt.name));
  if rooms_free(p_hotel, v_rt.name, p_check_in, p_check_out) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_rt.name);
  end if;
  if v_room is not null and exists (
       select 1 from bookings b
       where b.hotel_id = p_hotel and b.room_number = v_room and b.status in ('booked', 'checked_in') and b.check_in < p_check_out and b.check_out > p_check_in) then
    return jsonb_build_object('ok', false, 'reason', 'room_taken');
  end if;

  if p_guest_id is not null then                                              -- a returning guest chosen from the guest search
    select * into v_guest from guests where id = p_guest_id and hotel_id = p_hotel;
    if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
    if v_guest.phone is null and length(v_digits) >= 7 then update guests set phone = norm_phone(p_phone) where id = v_guest.id; end if;
  elsif length(v_digits) >= 7 then                                              -- staff typed this number themselves, so matching an existing guest by phone is safe (it links no Telegram chat)
    select * into v_guest from guests where hotel_id = p_hotel and phone like '%' || v_digits order by created_at limit 1;
  end if;
  if v_guest.id is null then
    insert into guests (hotel_id, name, phone) values (p_hotel, left(trim(p_name), 80), norm_phone(p_phone)) returning * into v_guest;
  end if;

  insert into bookings (hotel_id, guest_id, room_type, room_number, check_in, check_out, source, created_by, status, checked_in_at,
                        discount_percent, discount_reason, discount_by)
  values (p_hotel, v_guest.id, v_rt.name, v_room, p_check_in, p_check_out, v_source, v_who,
          case when p_check_in_now then 'checked_in' else 'booked' end, case when p_check_in_now then now() end,
          v_disc, nullif(left(trim(coalesce(p_discount_reason, '')), 200), ''), case when v_disc > 0 then v_who end)
  returning * into v_booking;

  if coalesce(p_paid, 0) > 0 then
    insert into booking_payments (hotel_id, booking_id, amount, method, recorded_by)
    values (p_hotel, v_booking.id, p_paid, coalesce(nullif(trim(p_payment_method), ''), 'recorded at booking'), v_who);
  end if;

  return jsonb_build_object('ok', true, 'booking_id', v_booking.id, 'ref', upper(left(v_booking.id::text, 8)),
    'guest_name', v_guest.name, 'room_type', v_rt.name, 'nights', p_check_out - p_check_in,
    'discount_percent', v_booking.discount_percent, 'net_rate', v_booking.net_rate, 'total', (p_check_out - p_check_in) * coalesce(v_booking.net_rate, 0));
end
$$;

-- give, change or remove a discount on a stay that is booked or in the house
create or replace function staff_set_discount(p_id uuid, p_percent numeric, p_reason text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b   bookings%rowtype;
  v_p   numeric := coalesce(p_percent, 0);
  v_max numeric;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if v_b.status not in ('booked', 'checked_in') then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  if v_p < 0 or v_p > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if v_p > 0 and not coalesce(has_role(v_b.hotel_id, 'manager'), false) then
    select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = v_b.hotel_id and key = 'DISCOUNT_STAFF_MAX_PERCENT';
    if v_max is not null and v_p > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
  end if;
  update bookings set discount_percent = v_p, discount_reason = case when v_p > 0 then nullif(left(trim(coalesce(p_reason, '')), 200), '') end,
                      discount_by = case when v_p > 0 then jwt_email() end
  where id = p_id returning * into v_b;
  return jsonb_build_object('ok', true, 'discount_percent', v_b.discount_percent, 'net_rate', v_b.net_rate,
                            'total', (v_b.check_out - v_b.check_in) * coalesce(v_b.net_rate, 0));
end $$;

-- the booking function gains three arguments, so the old one (and the single-hotel wrapper that called it) goes
drop function if exists staff_create_booking(text, text, text, date, date, text, text, boolean, numeric, text);
drop function if exists staff_create_booking(uuid, text, text, text, date, date, text, text, boolean, numeric, text);

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('staff_create_booking', 'staff_set_discount') loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
end $$;
