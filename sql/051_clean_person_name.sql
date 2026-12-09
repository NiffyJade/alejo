-- Names taken over the phone are stored with normal capitals.
-- The voice assistant sometimes sends a name in capitals ("OLUWASEUN Adebayo", copied from spelled-out letters) or all lower case.
-- clean_person_name() turns a word that is ALL capitals or ALL lower case into "Capitalised" (also after a hyphen, so Abdul-Rahman works) and leaves
-- a word that already has mixed capitals alone (McDonald, OluwaSeun). phone_book_room uses it for new guests and for renaming; the rest is as in sql/050.
create or replace function clean_person_name(p text) returns text language sql immutable as $$
  select coalesce(string_agg(case when w = upper(w) or w = lower(w) then initcap(w) else w end, ' ' order by n), '')
    from unnest(string_to_array(regexp_replace(trim(coalesce(p, '')), '\s+', ' ', 'g'), ' ')) with ordinality as t(w, n)
   where w <> ''
$$;

create or replace function phone_book_room(p_hotel uuid, p_name text, p_phone text, p_email text, p_room_type text, p_check_in date, p_check_out date)
returns jsonb language plpgsql as $$
declare
  v_rt      room_types%rowtype;
  v_guest   guests%rowtype;
  v_booking bookings%rowtype;
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
  v_name    text := left(clean_person_name(p_name), 80);
begin
  if not exists (select 1 from hotels where id = p_hotel and active) then
    return jsonb_build_object('ok', false, 'reason', 'hotel');
  end if;
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in
     or p_check_in < v_today or p_check_out - p_check_in > 30 then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if v_name = '' or length(v_digits) < 7 then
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
    values (p_hotel, v_name, p_phone, nullif(p_email, ''))
    returning * into v_guest;
  elsif lower(regexp_replace(trim(v_guest.name), '\s+', ' ', 'g')) <> lower(v_name) then
    -- the caller's own name wins; the old one is kept in the notes
    update guests
       set name = v_name,
           notes = left(trim(both E'\n' from coalesce(notes, '') || E'\n' || 'Name before a phone booking on ' || v_today || ': ' || v_guest.name), 2000),
           updated_at = now(), updated_by = 'phone booking'
     where id = v_guest.id;
    perform log_activity(p_hotel, 'guest_renamed', 'guest', v_guest.id::text,
      'A phone booking changed a guest''s name from ' || v_guest.name || ' to ' || v_name,
      jsonb_build_object('old_name', v_guest.name, 'new_name', v_name));
  end if;

  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source)
  values (p_hotel, v_guest.id, v_rt.name, p_check_in, p_check_out, 'phone')
  returning * into v_booking;

  return jsonb_build_object('ok', true, 'booking_id', v_booking.id, 'ref', upper(left(v_booking.id::text, 8)),
    'room_type', v_rt.name, 'rate', v_rt.nightly_rate, 'nights', p_check_out - p_check_in);
end
$$;
