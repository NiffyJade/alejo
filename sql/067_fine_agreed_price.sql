-- An agreed TOTAL for a stay can be any amount of kobo: 100,000 over 3 nights is 33,333.3333 a night, and 3 nights at that come to 100,000.00 once the
-- total is rounded to the kobo. So the agreed price a night is kept to 4 decimals (was 2), and every place that multiplies it by the nights now rounds
-- the room's total to the kobo. With at most 99 room-nights the rounded total is exactly the total that was typed.
-- Normal prices (whole naira, or 2 decimals) are unchanged: rounding them to the kobo does nothing.
-- The generated column net_rate has to be dropped and added again to change the type under it, and the trigger that names agreed_rate has to be
-- dropped and made again. Apply as ONE request (one transaction): python -I -X utf8 -c "import sys; sys.path.insert(0,'execution'); import supabase_admin as s; s.run_sql(open('sql/067_fine_agreed_price.sql',encoding='utf-8').read())"
drop trigger activity_agreed_price on bookings;
alter table bookings drop column net_rate;
alter table bookings alter column agreed_rate type numeric(14,4);
alter table bookings add column net_rate numeric generated always as (coalesce(agreed_rate, round(nightly_rate * (1::numeric - discount_percent / 100::numeric)))) stored;
CREATE TRIGGER activity_agreed_price AFTER UPDATE OF agreed_rate ON public.bookings FOR EACH ROW EXECUTE FUNCTION activity_on_agreed_price();

CREATE OR REPLACE FUNCTION public.bank_transfer_due(p_hotel uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
declare
  v_set   text := trim(coalesce((select value from hotel_settings where hotel_id = p_hotel and key = 'BANK_REMINDER_HOURS'), ''));
  v_hours int  := case when v_set ~ '^\d{1,3}$' then v_set::int else 3 end;
  v_due   jsonb;
begin
  if v_hours = 0 then
    return jsonb_build_object('due', '[]'::jsonb);
  end if;

  select coalesce(jsonb_agg(to_jsonb(d) - 'created_at' order by d.created_at), '[]'::jsonb) into v_due
  from (
    select w.reference, w.created_at, w.remind_count + 1 as number,
           floor(extract(epoch from now() - w.created_at) / 3600)::int as hours,
           w.payload ->> 'pay' as pay, w.payload ->> 'name' as name, w.payload ->> 'phone' as phone, w.payload ->> 'proof' as proof,
           s.rooms, s.check_in, s.check_out, s.amount
    from web_bookings w
    cross join lateral (                                  -- the rooms of this website booking that are still on, as they are now
      select string_agg(t.n || ' x ' || t.room_type, ', ' order by t.room_type) as rooms,
             min(t.check_in) as check_in, max(t.check_out) as check_out, round(sum(t.money)) as amount
      from (select b.room_type, count(*) as n, min(b.check_in) as check_in, max(b.check_out) as check_out,
                   sum(round(coalesce(b.net_rate, 0) * (b.check_out - b.check_in), 2)) as money
            from jsonb_array_elements(w.result -> 'bookings') x
            join bookings b on b.id = (x ->> 'id')::uuid and b.hotel_id = w.hotel_id
            where b.status in ('booked', 'checked_in')
            group by b.room_type) t
    ) s
    where w.hotel_id = p_hotel and w.payload ->> 'pay' in ('bank_transfer', 'flutterwave')
      and s.rooms is not null                             -- not entered, or cancelled: nothing to chase
      and w.remind_count < 3
      and w.created_at <= now() - make_interval(hours => v_hours)
      and (w.reminded_at is null or w.reminded_at <= now() - interval '23 hours')
      -- staff may record the whole transfer on any one of the rooms
      and coalesce((select sum(p.amount) from jsonb_array_elements(w.result -> 'bookings') x
                    join booking_payments p on p.booking_id = (x ->> 'id')::uuid and p.hotel_id = w.hotel_id), 0) <= 0
    order by w.created_at
    limit 6                                               -- one Telegram message; the rest go on the next run
  ) d;

  return jsonb_build_object('due', v_due);
end
$function$;

CREATE OR REPLACE FUNCTION public.claim_staff_alerts(p_limit integer DEFAULT 200)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
      'tz', hotel_tz(m.hotel_id), 'hotel_name', (select h.name from hotels h where h.id = m.hotel_id),
      'booking', case when b.id is null then null else jsonb_build_object(
          'group_id', coalesce(b.group_id::text, b.web_ref), 'guest', g.name, 'phone', g.phone, 'room_type', b.room_type, 'room_number', b.room_number,
          'guest_chat', g.telegram_chat_id, 'check_in', b.check_in, 'check_out', b.check_out, 'status', b.status, 'source', b.source, 'by_login', m.actor is not null,
          'total', round((b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0), 2),
          'paid', coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0),
          'method', (select p.method from booking_payments p where p.booking_id = b.id and p.amount > 0 order by p.created_at desc, p.id desc limit 1)) end
    ) order by m.id), '[]'::jsonb) into v
  from mark m
  left join bookings b on b.id = m.booking_id
  left join guests g on g.id = b.guest_id
  left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type;
  return v;
end $function$;

CREATE OR REPLACE FUNCTION public.daily_digest(p_hotel uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
AS $function$
declare
  v_tz    text := hotel_tz(p_hotel);
  v_today date := (now() at time zone hotel_tz(p_hotel))::date;
  v_since timestamptz := now() - interval '24 hours';
  v_out   jsonb;
begin
  with stays as (
    -- every stay still to come or in progress, with what the guest still owes (nights x rate minus payments recorded)
    select b.id, b.status, b.check_in, b.check_out, b.room_type, b.room_number, g.name,
           greatest(0, round((b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0), 2)
                       - coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0)) as balance
    from bookings b join guests g on g.id = b.guest_id left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type
    where b.hotel_id = p_hotel and b.status in ('booked', 'checked_in')
  ), fresh as (
    select b.source, round((b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0), 2) as value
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
$function$;

CREATE OR REPLACE FUNCTION public.earnings_report(p_hotel uuid, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
           round((b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0), 2)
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
                 'rooms',    coalesce((select round(sum(rate), 2) from nights where nights.night = dd.day), 0),
                 'services', coalesce((select sum(amount) from svc where svc.day = dd.day), 0),
                 'nights',   (select count(*) from nights where nights.night = dd.day)) order by dd.day), '[]'::jsonb)
               from days dd),
    'by_method', (select coalesce(jsonb_agg(jsonb_build_object('name', method, 'amount', amt, 'count', n) order by amt desc), '[]'::jsonb)
                  from (select method, sum(amount) as amt, count(*) filter (where amount > 0) as n from pays group by method) m),
    'by_source', (select coalesce(jsonb_agg(jsonb_build_object('name', source, 'amount', amt, 'nights', n) order by amt desc), '[]'::jsonb)
                  from (select source, round(sum(rate), 2) as amt, count(*) as n from nights group by source) s),
    'by_room_type', (select coalesce(jsonb_agg(jsonb_build_object('name', room_type, 'amount', amt, 'nights', n) order by amt desc), '[]'::jsonb)
                     from (select coalesce(room_type, 'Not set') as room_type, round(sum(rate), 2) as amt, count(*) as n from nights group by 1) r),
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
end $function$;

CREATE OR REPLACE FUNCTION public.earnings_totals(p_hotel uuid, p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
    'rooms_value',    (select round(coalesce(sum(rate), 0), 2) from nights),
    'discounts',      (select round(coalesce(sum(list_rate - rate), 0), 2) from nights),
    'nights_sold',    (select count(*) from nights),
    'stays',          (select count(distinct id) from nights),
    'services_value', (select coalesce(sum(s.amount), 0) from service_bookings s
                        where s.hotel_id = p_hotel and s.status = 'booked' and s.starts_on between p_from and p_to),
    'room_nights',    (select coalesce(sum(total_rooms), 0) from room_types where hotel_id = p_hotel and active) * (p_to - p_from + 1))
$function$;

CREATE OR REPLACE FUNCTION public.flw_apply(p_hotel uuid, p_ref text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_p     flw_payments%rowtype;
  v_ids   uuid[];
  v_hand  numeric;
  v_state text;
  v_done  numeric := 0;
  v_esc   uuid;
begin
  select array_agg(id order by created_at, id) into v_ids from bookings where hotel_id = p_hotel and web_ref = p_ref and status <> 'cancelled';
  if v_ids is null then return jsonb_build_object('recorded', 0); end if;
  perform 1 from bookings where id = any(v_ids) order by id for update;
  for v_p in select * from flw_payments where hotel_id = p_hotel and tx_ref = p_ref and state in ('waiting', 'unmatched') order by received_at for update loop
    -- staff may have checked Flutterwave and typed it in already: do not count it twice
    select coalesce(sum(amount), 0) into v_hand from booking_payments
     where booking_id = any(v_ids) and lower(coalesce(method, '')) = 'flutterwave' and recorded_by is distinct from 'Flutterwave';
    if v_hand >= v_p.amount then
      v_state := 'already';
    else
      perform spread_payment(v_ids, v_p.amount, 'flutterwave', 'transaction ' || v_p.tx_id, 'Flutterwave');
      v_state := 'recorded';
      v_done := v_done + v_p.amount;
    end if;
    update flw_payments set state = v_state where hotel_id = p_hotel and tx_id = v_p.tx_id;
  end loop;
  if v_done > 0 then                               -- the Inbox item said "NOT yet confirmed": say that it now is
    select (result ->> 'escalation_id')::uuid into v_esc from web_bookings where hotel_id = p_hotel and reference = p_ref;
    update escalations set question = question || ' UPDATE: Flutterwave confirmed ' || act_money(v_done) || ' and it is recorded on the booking.'
     where id = v_esc and hotel_id = p_hotel;
  end if;
  return jsonb_build_object('recorded', v_done,
    'guest', (select act_guest(guest_id) from bookings where id = v_ids[1]),
    'balance', greatest(0, (select sum(round((check_out - check_in) * coalesce(net_rate, 0), 2)) from bookings where id = any(v_ids))
                           - (select coalesce(sum(amount), 0) from booking_payments where booking_id = any(v_ids))));
end $function$;

CREATE OR REPLACE FUNCTION public.spread_payment(p_ids uuid[], p_amount numeric, p_method text, p_note text, p_who text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_batch uuid := case when array_length(p_ids, 1) > 1 then gen_random_uuid() end;
  v_left  numeric := abs(round(p_amount, 2));
  v_parts numeric[] := '{}';
  v_part  numeric;
  r       record;
begin
  for r in                                     -- what each room still owes (or, for a refund, what it has been paid), in the order given
    select greatest(0, case when p_amount > 0 then round((b.check_out - b.check_in) * coalesce(b.net_rate, 0), 2) - x.paid else x.paid end) as room
    from unnest(p_ids) with ordinality u(id, n)
    join bookings b on b.id = u.id
    cross join lateral (select coalesce(sum(p.amount), 0) as paid from booking_payments p where p.booking_id = b.id) x
    order by u.n
  loop
    v_part := least(r.room, v_left);
    v_left := v_left - v_part;
    v_parts := v_parts || v_part;
  end loop;
  v_parts[1] := v_parts[1] + v_left;           -- anything over stays on the first room

  insert into booking_payments (hotel_id, booking_id, amount, method, note, recorded_by, batch_id)
  select b.hotel_id, b.id, sign(p_amount) * v_parts[u.n], p_method, p_note, p_who, v_batch
  from unnest(p_ids) with ordinality u(id, n)
  join bookings b on b.id = u.id
  where v_parts[u.n] > 0;
end $function$;

CREATE OR REPLACE FUNCTION public.staff_create_booking(p_hotel uuid, p_name text, p_phone text, p_room_type text, p_check_in date, p_check_out date, p_source text DEFAULT 'walk-in'::text, p_room_number text DEFAULT NULL::text, p_check_in_now boolean DEFAULT false, p_paid numeric DEFAULT 0, p_payment_method text DEFAULT NULL::text, p_guest_id uuid DEFAULT NULL::uuid, p_discount numeric DEFAULT 0, p_discount_reason text DEFAULT NULL::text, p_price numeric DEFAULT NULL::numeric, p_left boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_rt      room_types%rowtype;
  v_guest   guests%rowtype;
  v_booking bookings%rowtype;
  v_tz      text := hotel_tz(p_hotel);
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_room    text := left(nullif(trim(coalesce(p_room_number, '')), ''), 20);
  v_who     text := jwt_email();
  v_disc    numeric := coalesce(p_discount, 0);
  v_agreed  numeric;
  v_max     numeric;
  v_left    boolean := coalesce(p_left, false);
  v_from    date;
  v_source  text := case when p_source in ('walk-in', 'phone', 'online', 'booking.com', 'other') then p_source else 'other' end;
  v_status  text;
  v_in_at   timestamptz;
  v_out_at  timestamptz;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  if coalesce(trim(p_name), '') = '' then return jsonb_build_object('ok', false, 'reason', 'name'); end if;
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in
     or p_check_in < v_today - 7 or p_check_out - p_check_in > 90 then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if coalesce(p_paid, 0) < 0 then return jsonb_build_object('ok', false, 'reason', 'amount'); end if;
  if v_disc < 0 or v_disc > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if v_left and p_check_out > v_today then return jsonb_build_object('ok', false, 'reason', 'not_left'); end if;     -- cannot have left before the check-out day
  if p_check_in_now and not v_left and p_check_in > v_today then return jsonb_build_object('ok', false, 'reason', 'not_today'); end if;

  select * into v_rt from room_types where hotel_id = p_hotel and active and lower(name) = lower(coalesce(p_room_type, ''));
  if not found then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;

  if p_price is not null then                                   -- an agreed price a night wins over a percentage
    if p_price < 0 or coalesce(v_rt.nightly_rate, 0) <= 0 or round(p_price, 4) > v_rt.nightly_rate then
      return jsonb_build_object('ok', false, 'reason', 'price', 'room_type', v_rt.name, 'list', coalesce(v_rt.nightly_rate, 0));
    end if;
    v_agreed := case when round(p_price, 4) < v_rt.nightly_rate then round(p_price, 4) end;
    v_disc := case when v_agreed is null then 0 else round((1 - v_agreed / v_rt.nightly_rate) * 100, 2) end;
  end if;
  if (v_disc > 0 or v_agreed is not null) and not coalesce(has_role(p_hotel, 'manager'), false) then   -- front desk may be capped (DISCOUNT_STAFF_MAX_PERCENT)
    select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = p_hotel and key = 'DISCOUNT_STAFF_MAX_PERCENT';
    if v_max is not null and v_disc > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
  end if;

  perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_rt.name));
  v_from := greatest(p_check_in, v_today);                      -- only the nights from today on can still be sold
  if not v_left and p_check_out > v_from then
    if rooms_free(p_hotel, v_rt.name, v_from, p_check_out) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_rt.name);
    end if;
    if v_room is not null and exists (
         select 1 from bookings b
         where b.hotel_id = p_hotel and b.room_number = v_room and b.status in ('booked', 'checked_in') and b.check_in < p_check_out and b.check_out > v_from) then
      return jsonb_build_object('ok', false, 'reason', 'room_taken');
    end if;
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

  v_status := case when v_left then 'checked_out' when p_check_in_now then 'checked_in' else 'booked' end;
  if v_status <> 'booked' then
    v_in_at := case when p_check_in < v_today then (p_check_in::timestamp + interval '12 hours') at time zone v_tz else now() end;
  end if;
  if v_left then
    v_out_at := least(now(), (p_check_out::timestamp + interval '12 hours') at time zone v_tz);
  end if;

  insert into bookings (hotel_id, guest_id, room_type, room_number, check_in, check_out, source, created_by, status, checked_in_at, checked_out_at,
                        discount_percent, discount_reason, discount_by, agreed_rate)
  values (p_hotel, v_guest.id, v_rt.name, v_room, p_check_in, p_check_out, v_source, v_who, v_status, v_in_at, v_out_at,
          v_disc, case when v_disc > 0 or v_agreed is not null then nullif(left(trim(coalesce(p_discount_reason, '')), 200), '') end,
          case when v_disc > 0 or v_agreed is not null then v_who end, v_agreed)
  returning * into v_booking;

  if coalesce(p_paid, 0) > 0 then
    insert into booking_payments (hotel_id, booking_id, amount, method, recorded_by)
    values (p_hotel, v_booking.id, p_paid, coalesce(nullif(trim(p_payment_method), ''), 'recorded at booking'), v_who);
  end if;

  return jsonb_build_object('ok', true, 'booking_id', v_booking.id, 'ref', upper(left(v_booking.id::text, 8)),
    'guest_name', v_guest.name, 'room_type', v_rt.name, 'nights', p_check_out - p_check_in, 'status', v_status, 'late', p_check_in < v_today,
    'discount_percent', v_booking.discount_percent, 'net_rate', v_booking.net_rate, 'total', round((p_check_out - p_check_in) * coalesce(v_booking.net_rate, 0), 2));
end
$function$;

CREATE OR REPLACE FUNCTION public.staff_guest_profile(p_hotel uuid, p_guest uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare g guests%rowtype; v jsonb;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into g from guests where id = p_guest and hotel_id = p_hotel;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  select jsonb_build_object(
    'ok', true,
    'guest', jsonb_build_object('id', g.id, 'name', g.name, 'phone', g.phone, 'notes', g.notes, 'usual_discount', g.usual_discount,
                                'telegram', g.telegram_chat_id is not null, 'since', g.created_at),
    'totals', jsonb_build_object(
      'stays', count(*) filter (where b.status <> 'cancelled'),
      'nights', coalesce(sum(b.check_out - b.check_in) filter (where b.status <> 'cancelled'), 0),
      'spent', (select coalesce(sum(p.amount), 0) from booking_payments p join bookings bb on bb.id = p.booking_id where bb.guest_id = g.id and bb.hotel_id = p_hotel),
      'discounts', coalesce(sum(round((b.check_out - b.check_in) * (coalesce(b.nightly_rate, 0) - coalesce(b.net_rate, b.nightly_rate, 0)), 2)) filter (where b.status <> 'cancelled'), 0)),
    'stays', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'ref', upper(left(s.id::text, 8)), 'room_type', s.room_type, 'room_number', s.room_number, 'check_in', s.check_in, 'check_out', s.check_out,
        'status', s.status, 'source', s.source, 'booked_by', s.created_by, 'nights', s.check_out - s.check_in, 'net_rate', s.net_rate,
        'discount_percent', s.discount_percent, 'total', round((s.check_out - s.check_in) * coalesce(s.net_rate, 0), 2),
        'paid', coalesce((select sum(p.amount) from booking_payments p where p.booking_id = s.id), 0)) order by s.check_in desc)
      from (select * from bookings x where x.guest_id = g.id and x.hotel_id = p_hotel order by x.check_in desc, x.created_at desc limit 30) s), '[]'::jsonb))
  into v
  from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel;
  return v;
end $function$;

CREATE OR REPLACE FUNCTION public.staff_set_discount(p_id uuid, p_percent numeric, p_reason text DEFAULT NULL::text, p_price numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_b      bookings%rowtype;
  v_p      numeric := coalesce(p_percent, 0);
  v_agreed numeric;
  v_max    numeric;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if v_b.status not in ('booked', 'checked_in') then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  if p_price is not null then
    if p_price < 0 or coalesce(v_b.nightly_rate, 0) <= 0 or round(p_price, 4) > v_b.nightly_rate then
      return jsonb_build_object('ok', false, 'reason', 'price', 'room_type', v_b.room_type, 'list', coalesce(v_b.nightly_rate, 0));
    end if;
    v_agreed := case when round(p_price, 4) < v_b.nightly_rate then round(p_price, 4) end;
    v_p := case when v_agreed is null then 0 else round((1 - v_agreed / v_b.nightly_rate) * 100, 2) end;
  end if;
  if v_p < 0 or v_p > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if (v_p > 0 or v_agreed is not null) and not coalesce(has_role(v_b.hotel_id, 'manager'), false) then
    select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = v_b.hotel_id and key = 'DISCOUNT_STAFF_MAX_PERCENT';
    if v_max is not null and v_p > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
  end if;
  update bookings set discount_percent = v_p, agreed_rate = v_agreed,
                      discount_reason = case when v_p > 0 or v_agreed is not null then nullif(left(trim(coalesce(p_reason, '')), 200), '') end,
                      discount_by = case when v_p > 0 or v_agreed is not null then jwt_email() end
  where id = p_id returning * into v_b;
  return jsonb_build_object('ok', true, 'discount_percent', v_b.discount_percent, 'net_rate', v_b.net_rate,
                            'total', round((v_b.check_out - v_b.check_in) * coalesce(v_b.net_rate, 0), 2));
end $function$;

CREATE OR REPLACE FUNCTION public.staff_set_room_type(p_id uuid, p_room_type text, p_keep_price boolean DEFAULT false, p_room text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_b     bookings%rowtype;
  v_rt    room_types%rowtype;
  v_today date;
  v_from  date;
  v_to    date;
  v_room  text := left(nullif(trim(coalesce(p_room, '')), ''), 20);
  v_old   numeric;            -- what the guest pays a night now
  v_new   numeric;            -- what they will pay a night
  v_agreed numeric;
  v_pct   numeric;
  v_max   numeric;
  v_was   text;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if v_b.status not in ('booked', 'checked_in') then return jsonb_build_object('ok', false, 'reason', 'done'); end if;
  select * into v_rt from room_types where hotel_id = v_b.hotel_id and name = p_room_type and active;
  if not found then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;
  if v_rt.name = v_b.room_type then return jsonb_build_object('ok', false, 'reason', 'same_type', 'room_type', v_b.room_type); end if;
  if coalesce(v_rt.nightly_rate, 0) <= 0 then return jsonb_build_object('ok', false, 'reason', 'price', 'room_type', v_rt.name, 'list', 0); end if;

  -- a room of the new type for the nights to come (nights already past do not matter)
  v_today := (now() at time zone hotel_tz(v_b.hotel_id))::date;
  v_from := greatest(v_b.check_in, v_today); v_to := v_b.check_out;
  if v_to <= v_from then v_to := v_from + 1; end if;                   -- a guest who is overdue still sleeps here tonight
  perform pg_advisory_xact_lock(hashtext('room:' || v_b.hotel_id::text || ':' || v_rt.name));   -- same lock as every way of booking
  if coalesce(rooms_free(v_b.hotel_id, v_rt.name, v_from, v_to, v_b.id), 0) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_rt.name);
  end if;
  if v_room is not null and exists (
       select 1 from bookings b
       where b.hotel_id = v_b.hotel_id and b.id <> p_id and b.room_number = v_room and b.status in ('booked', 'checked_in')
         and b.check_in < v_b.check_out and b.check_out > v_b.check_in) then
    return jsonb_build_object('ok', false, 'reason', 'room_taken');
  end if;

  v_old := coalesce(v_b.net_rate, 0); v_was := v_b.room_type;
  if p_keep_price and v_old < v_rt.nightly_rate then
    v_agreed := v_old; v_pct := round((1 - v_old / v_rt.nightly_rate) * 100, 2); v_new := v_old;
    if not coalesce(has_role(v_b.hotel_id, 'manager'), false) then
      select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = v_b.hotel_id and key = 'DISCOUNT_STAFF_MAX_PERCENT';
      if v_max is not null and v_pct > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
    end if;
  elsif v_b.agreed_rate is not null then
    v_agreed := null; v_pct := 0; v_new := v_rt.nightly_rate;           -- a fixed price was for the old room
  else
    v_agreed := null; v_pct := v_b.discount_percent; v_new := round(v_rt.nightly_rate * (1 - v_pct / 100));
  end if;

  -- the trigger bookings_stamp_rate puts the new room's list price on the stay when the room type changes
  update bookings set room_type = v_rt.name, room_number = v_room, agreed_rate = v_agreed, discount_percent = v_pct,
         discount_reason = case when v_pct > 0 or v_agreed is not null then
                                  case when p_keep_price and v_agreed is not null then 'Upgrade from ' || v_b.room_type || ', price kept' else v_b.discount_reason end end,
         discount_by = case when v_pct > 0 or v_agreed is not null then case when p_keep_price and v_agreed is not null then jwt_email() else v_b.discount_by end end
   where id = p_id returning * into v_b;

  perform log_activity(v_b.hotel_id, 'room_changed', 'booking', v_b.id::text,
    'Moved ' || act_guest(v_b.guest_id) || ' from ' || v_was || ' to ' || v_b.room_type || ', ' || act_day(v_b.check_in) || ' to ' || act_day(v_b.check_out)
      || case when v_b.net_rate = v_old then ', price a night unchanged' else ', price a night ' || v_old::bigint || ' became ' || v_b.net_rate::bigint end,
    jsonb_build_object('ref', upper(left(v_b.id::text, 8)), 'from', v_was, 'to', v_b.room_type));
  return jsonb_build_object('ok', true, 'room_type', v_b.room_type, 'net_rate', v_b.net_rate, 'was_rate', v_old,
                            'total', round((v_b.check_out - v_b.check_in) * coalesce(v_b.net_rate, 0), 2));
end $function$;
