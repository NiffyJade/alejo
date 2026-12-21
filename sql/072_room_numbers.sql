-- Each room type knows its room numbers, so staff can pick one from tiles (run after 071; safe to re-run).
--
-- room_types.room_numbers is the list of numbers a hotel has for that type. The dashboard shows them as tiles (which are free, which are
-- taken) wherever a number is given. A type with no numbers keeps the old typed box. A booking's number is still bookings.room_number,
-- and the database still refuses one that another stay holds on those dates.
--
-- A booking of several rooms can now carry its numbers too: a line in p_rooms may have "numbers": ["225", "226"].

alter table room_types add column if not exists room_numbers text[] not null default '{}';

CREATE OR REPLACE FUNCTION public.staff_create_group(p_hotel uuid, p_name text, p_phone text, p_check_in date, p_check_out date, p_rooms jsonb, p_source text DEFAULT 'walk-in'::text, p_check_in_now boolean DEFAULT false, p_paid numeric DEFAULT 0, p_payment_method text DEFAULT NULL::text, p_guest_id uuid DEFAULT NULL::uuid, p_discount_reason text DEFAULT NULL::text, p_left boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
        v_r := staff_create_booking(p_hotel, p_name, p_phone, v_line ->> 'type', v_in, v_out, p_source, nullif(v_line -> 'numbers' ->> (i - 1), ''),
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
end $function$
;

-- Dee Rocket's rooms, as the hotel listed them (only where no list has been set yet)
update room_types set room_numbers = array['221', '222', '223']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = 'Studio Room' and room_numbers = '{}';
update room_types set room_numbers = array['225', '226', '227', '228', '229', '0246', '1235', '0251']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = 'Standard Room' and room_numbers = '{}';
update room_types set room_numbers = array['0242', '0243', '0244', '0245', '0247', '0248', '0249', '0250', '1241', '1236']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = 'Delad Room' and room_numbers = '{}';
update room_types set room_numbers = array['231', '232', '233']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = 'Superior Executive' and room_numbers = '{}';
update room_types set room_numbers = array['234', '2252', '2253', '2258', '2263']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = 'Delad Executive Room' and room_numbers = '{}';
update room_types set room_numbers = array['2254', '2255', '2256', '2257', '2259', '2260', '2261', '2262']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = 'Business Executive Room' and room_numbers = '{}';
update room_types set room_numbers = array['1237', '1239', '1240']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = '1 Bed Apartment' and room_numbers = '{}';
update room_types set room_numbers = array['1238']
 where hotel_id = (select id from hotels where slug = 'deerocket') and name = '2 Bed Apartment' and room_numbers = '{}';
