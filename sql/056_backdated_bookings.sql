-- Record a stay that already began (run after 055; safe to re-run).
--
-- A busy desk cannot always type a guest in at the counter. Staff may now enter a booking whose check-in was up to 7 days ago:
--   * check-in may be any day from 7 days ago on (before: not before today);
--   * "the guest is here" (p_check_in_now) now works for any arrival up to today, not only today. The stay is marked checked in on its
--     arrival day (noon, the hotel's time), so reports and the activity log tell the truth;
--   * new p_left: the guest has already gone. Needs a check-out day of today or earlier. The stay is entered as checked out, with its
--     real dates, and no longer holds a room.
-- Availability: only the nights from today on can still be sold, so only those are checked. A stay that is wholly in the past, or one
-- that has already left, is history and is never refused for lack of rooms (a never-checked-in booking from last week must not stop
-- the desk writing down who actually slept there). Room numbers are checked the same way.
-- The activity log says "recorded late" for a stay entered after its arrival day, and "already checked out" when it was entered as left,
-- so a manager can see them. (The Telegram message to the staff group says so too: supabase/functions/staff-alerts.)
-- Everything else about both functions is unchanged.

drop function if exists staff_create_booking(uuid, text, text, text, date, date, text, text, boolean, numeric, text, uuid, numeric, text, numeric);
create or replace function staff_create_booking(p_hotel uuid, p_name text, p_phone text, p_room_type text, p_check_in date, p_check_out date,
                                                p_source text default 'walk-in', p_room_number text default null, p_check_in_now boolean default false,
                                                p_paid numeric default 0, p_payment_method text default null,
                                                p_guest_id uuid default null, p_discount numeric default 0, p_discount_reason text default null,
                                                p_price numeric default null, p_left boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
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
    if p_price < 0 or coalesce(v_rt.nightly_rate, 0) <= 0 or round(p_price, 2) > v_rt.nightly_rate then
      return jsonb_build_object('ok', false, 'reason', 'price', 'room_type', v_rt.name, 'list', coalesce(v_rt.nightly_rate, 0));
    end if;
    v_agreed := case when round(p_price, 2) < v_rt.nightly_rate then round(p_price, 2) end;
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
    'discount_percent', v_booking.discount_percent, 'net_rate', v_booking.net_rate, 'total', (p_check_out - p_check_in) * coalesce(v_booking.net_rate, 0));
end
$$;
revoke execute on function staff_create_booking(uuid, text, text, text, date, date, text, text, boolean, numeric, text, uuid, numeric, text, numeric, boolean) from public, anon;
grant execute on function staff_create_booking(uuid, text, text, text, date, date, text, text, boolean, numeric, text, uuid, numeric, text, numeric, boolean) to authenticated, service_role;

-- ---------------------------------------------------------------- rooms booked together: each room follows the same rules on its own dates
drop function if exists staff_create_group(uuid, text, text, date, date, jsonb, text, boolean, numeric, text, uuid, text);
create or replace function staff_create_group(p_hotel uuid, p_name text, p_phone text, p_check_in date, p_check_out date, p_rooms jsonb,
                                              p_source text default 'walk-in', p_check_in_now boolean default false, p_paid numeric default 0,
                                              p_payment_method text default null, p_guest_id uuid default null, p_discount_reason text default null,
                                              p_left boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_line   jsonb;
  v_r      jsonb;
  v_fail   jsonb;
  v_ids    uuid[] := '{}';
  v_guest  uuid := p_guest_id;
  v_total  numeric := 0;
  v_count  int := 0;
  v_type   text;
  v_group  uuid := gen_random_uuid();
  v_in     date;
  v_out    date;
  v_today  date := (now() at time zone hotel_tz(p_hotel))::date;
  v_nights int := 0;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(p_rooms) is distinct from 'array' or jsonb_array_length(p_rooms) = 0 then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;
  if coalesce(p_paid, 0) < 0 then return jsonb_build_object('ok', false, 'reason', 'amount'); end if;
  for v_line in select value from jsonb_array_elements(p_rooms) loop
    if coalesce(v_line ->> 'qty', '') !~ '^[0-9]{1,2}$' or (v_line ->> 'qty')::int < 1 then return jsonb_build_object('ok', false, 'reason', 'room_number_of'); end if;
    if nullif(v_line ->> 'nights', '') is not null and (v_line ->> 'nights') !~ '^[0-9]{1,2}$' then return jsonb_build_object('ok', false, 'reason', 'dates'); end if;
    begin
      if nullif(v_line ->> 'check_in', '') is not null then v_in := (v_line ->> 'check_in')::date; end if;
    exception when others then return jsonb_build_object('ok', false, 'reason', 'dates');
    end;
    v_count := v_count + (v_line ->> 'qty')::int;
  end loop;
  if v_count > 30 then return jsonb_build_object('ok', false, 'reason', 'room_number_of'); end if;

  -- every room lock first, in name order (as website_book does), so two large bookings never deadlock
  for v_type in select distinct rt.name from jsonb_array_elements(p_rooms) x
                join room_types rt on rt.hotel_id = p_hotel and rt.active and lower(rt.name) = lower(x ->> 'type') order by rt.name loop
    perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_type));
  end loop;

  begin
    for v_line in select value from jsonb_array_elements(p_rooms) loop
      v_in  := coalesce(nullif(v_line ->> 'check_in', '')::date, p_check_in);
      v_out := case when nullif(v_line ->> 'nights', '') is not null then v_in + (v_line ->> 'nights')::int
                    when nullif(v_line ->> 'check_in', '') is not null then v_in + (p_check_out - p_check_in)
                    else p_check_out end;
      for i in 1 .. (v_line ->> 'qty')::int loop
        -- rooms that have already left are entered as left; the others that have already arrived are checked in when asked
        v_r := staff_create_booking(p_hotel, p_name, p_phone, v_line ->> 'type', v_in, v_out, p_source, null,
                                    p_check_in_now and v_in <= v_today and not (p_left and v_out <= v_today), 0, null,
                                    v_guest, coalesce((v_line ->> 'discount')::numeric, 0), p_discount_reason, (v_line ->> 'price')::numeric,
                                    p_left and v_out <= v_today);
        if not coalesce((v_r ->> 'ok')::boolean, false) then
          v_fail := v_r || jsonb_build_object('room_type', coalesce(v_r ->> 'room_type', v_line ->> 'type'));
          raise exception using errcode = 'AL001';                       -- undo the rooms already entered
        end if;
        v_ids := v_ids || (v_r ->> 'booking_id')::uuid;
        v_total := v_total + (v_r ->> 'total')::numeric;
        v_nights := greatest(v_nights, (v_r ->> 'nights')::int);
        if v_guest is null then select guest_id into v_guest from bookings where id = v_ids[1]; end if;
      end loop;
    end loop;
  exception when sqlstate 'AL001' then
    return v_fail;
  end;

  if array_length(v_ids, 1) > 1 then update bookings set group_id = v_group where id = any(v_ids); end if;
  if coalesce(p_paid, 0) > 0 then
    perform spread_payment(v_ids, p_paid, coalesce(left(nullif(trim(coalesce(p_payment_method, '')), ''), 40), 'recorded at booking'), null, jwt_email());
  end if;

  return jsonb_build_object('ok', true, 'booking_id', v_ids[1], 'ref', upper(left(v_ids[1]::text, 8)), 'ids', to_jsonb(v_ids),
    'guest_name', (select name from guests where id = v_guest), 'rooms', array_length(v_ids, 1), 'nights', v_nights, 'total', v_total);
end $$;
revoke execute on function staff_create_group(uuid, text, text, date, date, jsonb, text, boolean, numeric, text, uuid, text, boolean) from public, anon;
grant execute on function staff_create_group(uuid, text, text, date, date, jsonb, text, boolean, numeric, text, uuid, text, boolean) to authenticated, service_role;

-- ---------------------------------------------------------------- the activity log says when a stay was written down late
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
        || case when new.status = 'checked_in' then ', checked in at once' when new.status = 'checked_out' then ', already checked out' else '' end
        || case when new.check_in < (now() at time zone hotel_tz(new.hotel_id))::date then ', recorded late' else '' end,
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
revoke execute on function activity_on_booking() from public, anon, authenticated;
grant execute on function activity_on_booking() to service_role;
