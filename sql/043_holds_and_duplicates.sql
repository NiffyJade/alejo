-- Website holds count for Telegram and phone too, and staff are warned of a possible duplicate website booking
-- (run after 042; safe to re-run).
--
-- 1. A website guest who is paying has a short hold (sql/040, web_holds). Until now it only counted against other website
--    visitors, so Telegram or phone could sell the room meanwhile and the website guest, who might already have paid, was not
--    booked. rooms_free_unheld takes live holds off what Telegram and phone may offer and book. A guest's own hold (same phone)
--    never counts against them. The front desk is NOT affected: staff still see and book every room that is really free.
-- 2. website_book says so when the phone number already has a booking for the same nights (usually the form sent twice).
--    The booking is still entered: it may be wanted.

create or replace function rooms_free_unheld(p_hotel uuid, p_type text, p_in date, p_out date, p_phone text default null)
returns integer
language sql stable as $$
  select greatest(min(rooms_free(p_hotel, p_type, d::date, d::date + 1)
             - coalesce((select sum(h.qty) from web_holds h
                          where h.hotel_id = p_hotel and h.room_type = p_type and h.expires_at >= now()
                            and d::date >= h.check_in and d::date < h.check_out
                            and (length(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g')) < 7
                                 or h.phone is distinct from right(regexp_replace(p_phone, '\D', '', 'g'), 10))), 0))::int, 0)
  from generate_series(p_in::timestamp, p_out::timestamp - interval '1 day', interval '1 day') d
$$;
revoke all on function rooms_free_unheld(uuid, text, date, date, text) from public, anon, authenticated;
grant execute on function rooms_free_unheld(uuid, text, date, date, text) to service_role;

-- what Telegram (through bot_availability) and phone are told is free
CREATE OR REPLACE FUNCTION public.room_availability(p_hotel uuid, p_check_in date, p_check_out date, p_room_type text DEFAULT NULL::text)
 RETURNS TABLE(room_type text, available_rooms integer, nightly_rate numeric)
 LANGUAGE sql
 STABLE
AS $function$
  select rt.name, rooms_free_unheld(p_hotel, rt.name, p_check_in, p_check_out), rt.nightly_rate
  from room_types rt
  where rt.hotel_id = p_hotel and rt.active and (p_room_type is null or lower(rt.name) = lower(p_room_type))
  order by rt.nightly_rate nulls last, rt.name
$function$;

CREATE OR REPLACE FUNCTION public.telegram_book_room(p_hotel uuid, p_chat_id bigint, p_name text, p_phone text, p_verified boolean, p_room_type text, p_check_in date, p_check_out date)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
declare
  v_rt      room_types%rowtype;
  v_guest   guests%rowtype;
  v_booking bookings%rowtype;
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
  v_open    int;
begin
  if not exists (select 1 from hotels where id = p_hotel and active) then
    return jsonb_build_object('ok', false, 'reason', 'hotel');
  end if;
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in
     or p_check_in < v_today or p_check_out - p_check_in > 30 then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;

  select * into v_rt from room_types where hotel_id = p_hotel and active and lower(name) = lower(coalesce(p_room_type, ''));
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'room_type');
  end if;

  perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_rt.name));   -- same lock as every other way of booking

  if rooms_free_unheld(p_hotel, v_rt.name, p_check_in, p_check_out, p_phone) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_rt.name);
  end if;

  -- Who is booking: the guest already linked to this chat. A guest found only by a typed phone number is NOT linked
  -- (anyone could type someone else's number and start receiving their stay code); only a number shared with
  -- Telegram's own button (p_verified) may link a guest who booked earlier by phone.
  select * into v_guest from guests where hotel_id = p_hotel and telegram_chat_id = p_chat_id;
  if not found and p_verified and length(v_digits) >= 7 then
    select * into v_guest from guests
    where hotel_id = p_hotel and telegram_chat_id is null and phone like '%' || v_digits
    order by created_at limit 1;
    if found then
      update guests set telegram_chat_id = p_chat_id where id = v_guest.id;
    end if;
  end if;
  if v_guest.id is null then
    if coalesce(trim(p_name), '') = '' then
      return jsonb_build_object('ok', false, 'reason', 'name');
    end if;
    insert into guests (hotel_id, name, phone, telegram_chat_id)
    values (p_hotel, left(trim(p_name), 80), nullif(p_phone, ''), p_chat_id)
    returning * into v_guest;
  end if;

  -- a person cannot hold more than 3 upcoming reservations through the bot
  select count(*) into v_open from bookings
  where hotel_id = p_hotel and guest_id = v_guest.id and status = 'booked' and check_out >= v_today;
  if v_open >= 3 then
    return jsonb_build_object('ok', false, 'reason', 'limit');
  end if;

  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source)
  values (p_hotel, v_guest.id, v_rt.name, p_check_in, p_check_out, 'telegram')
  returning * into v_booking;

  delete from booking_drafts where hotel_id = p_hotel and chat_id = p_chat_id;

  return jsonb_build_object(
    'ok', true,
    'booking_id', v_booking.id,
    'ref', upper(left(v_booking.id::text, 8)),
    'room_type', v_rt.name,
    'rate', v_rt.nightly_rate,
    'nights', p_check_out - p_check_in,
    'guest_name', v_guest.name,
    'guest_phone', v_guest.phone,
    'check_in', p_check_in,
    'check_out', p_check_out
  );
end
$function$;

CREATE OR REPLACE FUNCTION public.phone_book_room(p_hotel uuid, p_name text, p_phone text, p_email text, p_room_type text, p_check_in date, p_check_out date)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
declare
  v_rt      room_types%rowtype;
  v_guest   guests%rowtype;
  v_booking bookings%rowtype;
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
begin
  if not exists (select 1 from hotels where id = p_hotel and active) then
    return jsonb_build_object('ok', false, 'reason', 'hotel');
  end if;
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in
     or p_check_in < v_today or p_check_out - p_check_in > 30 then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if coalesce(trim(p_name), '') = '' or length(v_digits) < 7 then
    return jsonb_build_object('ok', false, 'reason', 'details');
  end if;

  select * into v_rt from room_types where hotel_id = p_hotel and active and lower(name) = lower(coalesce(p_room_type, ''));
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'room_type');
  end if;

  perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_rt.name));   -- same lock as every other way of booking

  if rooms_free_unheld(p_hotel, v_rt.name, p_check_in, p_check_out, p_phone) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_rt.name);
  end if;

  -- a caller is the guest with that number (last 10 digits), created if new
  select * into v_guest from guests where hotel_id = p_hotel and phone like '%' || v_digits order by created_at limit 1;
  if not found then
    insert into guests (hotel_id, name, phone, email)
    values (p_hotel, left(trim(p_name), 80), p_phone, nullif(p_email, ''))
    returning * into v_guest;
  end if;

  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source)
  values (p_hotel, v_guest.id, v_rt.name, p_check_in, p_check_out, 'phone')
  returning * into v_booking;

  return jsonb_build_object('ok', true, 'booking_id', v_booking.id, 'ref', upper(left(v_booking.id::text, 8)),
    'room_type', v_rt.name, 'rate', v_rt.nightly_rate, 'nights', p_check_out - p_check_in);
end
$function$;

CREATE OR REPLACE FUNCTION public.website_book(p_hotel uuid, p_ref text, p_name text, p_phone text, p_email text, p_check_in date, p_check_out date, p_rooms jsonb, p_pay text, p_guests text DEFAULT NULL::text, p_special text DEFAULT NULL::text, p_proof text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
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
  v_dup     text;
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

  -- the same phone already booked for these nights: staff are warned, nothing is refused (looked up after the room lock above,
  -- so that two forms sent at the same moment still see each other)
  select string_agg(upper(left(b.id::text, 8)) || ' ' || b.room_type, ', ' order by b.created_at) into v_dup
    from bookings b join guests g on g.id = b.guest_id
   where b.hotel_id = p_hotel and b.status in ('booked', 'checked_in') and b.check_in < p_check_out and b.check_out > p_check_in
     and right(regexp_replace(coalesce(g.phone, ''), '\D', '', 'g'), 10) = v_digits;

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

  v_text := coalesce('POSSIBLE DUPLICATE: this phone number already has a booking for these nights (' || left(v_dup, 200)
                     || '). Check with the guest. ', '') || v_text;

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
$function$;
