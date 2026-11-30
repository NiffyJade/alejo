-- Early check-in moves the stay's start to today (run after 033; safe to re-run).
--
-- staff_set_status('checkin') used to check a guest in on any day without touching the dates, so a guest who arrived a day early sat
-- in a room that Alejo still counted as free that night (and could sell again, on Telegram, the phone or Booking.com).
-- Now, checking in before the booked arrival day makes the stay start today, which is what has happened:
--   * the extra nights are added at the price the booking was sold at (bookings.nightly_rate, sql/029), so the total grows with them;
--   * only if a room of that type is free for those nights (same rule and same lock as every other way of booking); otherwise the
--     check-in is refused and the screen says why;
--   * a guest who arrives late keeps the dates they booked (the missed nights stay theirs).
-- The repair at the end applies the same rule to stays already checked in early, such as a test booking checked in on 30 Nov 2026.

create or replace function staff_set_status(p_id uuid, p_action text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b     bookings%rowtype;
  v_today date;
  v_added int := 0;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if p_action = 'checkin' then
    if v_b.status <> 'booked' then return jsonb_build_object('ok', false, 'reason', 'not_booked'); end if;
    v_today := (now() at time zone hotel_tz(v_b.hotel_id))::date;
    if v_b.check_in > v_today then                                          -- arriving early: the stay starts today
      perform pg_advisory_xact_lock(hashtext('room:' || v_b.hotel_id::text || ':' || v_b.room_type));   -- same lock as every way of booking
      if coalesce(rooms_free(v_b.hotel_id, v_b.room_type, v_today, v_b.check_in, v_b.id), 0) < 1 then
        return jsonb_build_object('ok', false, 'reason', 'early_no_room', 'room_type', v_b.room_type, 'check_in', v_b.check_in);
      end if;
      v_added := v_b.check_in - v_today;
      update bookings set check_in = v_today where id = p_id;
    end if;
    update bookings set status = 'checked_in', checked_in_at = now() where id = p_id;
  elsif p_action = 'checkout' then
    if v_b.status <> 'checked_in' then return jsonb_build_object('ok', false, 'reason', 'not_in_house'); end if;
    update bookings set status = 'checked_out', checked_out_at = now() where id = p_id;
  else
    return jsonb_build_object('ok', false, 'reason', 'action');
  end if;
  return jsonb_build_object('ok', true, 'nights_added', v_added, 'check_in', (select check_in from bookings where id = p_id));
end
$$;

-- repair: a stay checked in before its arrival day starts on the day it was checked in
update bookings b
set check_in = (b.checked_in_at at time zone hotel_tz(b.hotel_id))::date
where b.status = 'checked_in' and b.checked_in_at is not null
  and (b.checked_in_at at time zone hotel_tz(b.hotel_id))::date < b.check_in;
