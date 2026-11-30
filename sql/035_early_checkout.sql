-- Early checkout shortens the stay to the nights used (run after 034; safe to re-run).
--
-- Checking a guest out before their last booked night freed the room for the nights left (a checked-out stay no longer counts as
-- taken), but the stay kept its booked dates, so its total, the balance owed and Earnings still counted nights nobody slept.
-- Now checking out early sets the departure to today, as with an early check-in in 034:
--   * the nights not used are no longer charged: total = nights x the price the booking was sold at (sql/029);
--   * a stay keeps at least one night (a guest who arrives and leaves the same day pays that night);
--   * payments already recorded are never changed: if the guest paid for nights they did not use, the hotel's refund policy decides;
--   * checking out on or after the booked departure day keeps the dates.
-- The repair at the end applies the same rule to stays already checked out early.

create or replace function staff_set_status(p_id uuid, p_action text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b       bookings%rowtype;
  v_today   date;
  v_added   int := 0;
  v_removed int := 0;
  v_out     date;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  v_today := (now() at time zone hotel_tz(v_b.hotel_id))::date;
  if p_action = 'checkin' then
    if v_b.status <> 'booked' then return jsonb_build_object('ok', false, 'reason', 'not_booked'); end if;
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
    v_out := greatest(v_today, v_b.check_in + 1);                          -- leaving early: the stay ends today (one night at least)
    if v_out < v_b.check_out then
      v_removed := v_b.check_out - v_out;
      update bookings set check_out = v_out where id = p_id;
    end if;
    update bookings set status = 'checked_out', checked_out_at = now() where id = p_id;
  else
    return jsonb_build_object('ok', false, 'reason', 'action');
  end if;
  select check_in, check_out into v_b.check_in, v_b.check_out from bookings where id = p_id;
  return jsonb_build_object('ok', true, 'nights_added', v_added, 'nights_removed', v_removed, 'check_in', v_b.check_in, 'check_out', v_b.check_out);
end
$$;

-- repair: a stay checked out before its booked departure ends on the day it was checked out (one night at least)
update bookings b
set check_out = greatest((b.checked_out_at at time zone hotel_tz(b.hotel_id))::date, b.check_in + 1)
where b.status = 'checked_out' and b.checked_out_at is not null
  and greatest((b.checked_out_at at time zone hotel_tz(b.hotel_id))::date, b.check_in + 1) < b.check_out;
