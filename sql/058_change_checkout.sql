-- Change the check-out day of a stay that is booked or in house (longer or shorter). Until now a stay could only be ended early (the
-- Check out button), never moved to a chosen day. The price follows the nights, at the rate the stay was sold at, and payments stay as
-- they are. Making a stay longer needs a room of that type free on the added nights and the room number free; the activity log already
-- writes "Changed the dates of ..." (activity_on_booking). Apply with: python -I -X utf8 execution/apply_sql.py sql/058_change_checkout.sql
create or replace function staff_set_checkout(p_id uuid, p_check_out date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_b     bookings%rowtype;
  v_today date;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if v_b.status not in ('booked', 'checked_in') then return jsonb_build_object('ok', false, 'reason', 'done'); end if;
  v_today := (now() at time zone hotel_tz(v_b.hotel_id))::date;
  if p_check_out is null or p_check_out <= v_b.check_in or p_check_out - v_b.check_in > 90
     or (v_b.status = 'checked_in' and p_check_out < v_today) then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if p_check_out = v_b.check_out then
    return jsonb_build_object('ok', true, 'nights_changed', 0, 'check_in', v_b.check_in, 'check_out', v_b.check_out);
  end if;
  if p_check_out > v_b.check_out then                                      -- longer: the added nights need the room
    perform pg_advisory_xact_lock(hashtext('room:' || v_b.hotel_id::text || ':' || v_b.room_type));   -- same lock as every way of booking
    if coalesce(rooms_free(v_b.hotel_id, v_b.room_type, v_b.check_out, p_check_out, v_b.id), 0) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_b.room_type);
    end if;
    if v_b.room_number is not null and exists (
         select 1 from bookings b
         where b.hotel_id = v_b.hotel_id and b.id <> p_id and b.room_number = v_b.room_number and b.status in ('booked', 'checked_in')
           and b.check_in < p_check_out and b.check_out > v_b.check_out) then
      return jsonb_build_object('ok', false, 'reason', 'room_taken');
    end if;
  end if;
  update bookings set check_out = p_check_out,
         checkout_reminder_sent_at = case when status = 'checked_in' then null else checkout_reminder_sent_at end   -- the reminder is for the new last day
   where id = p_id;
  return jsonb_build_object('ok', true, 'nights_changed', p_check_out - v_b.check_out, 'check_in', v_b.check_in, 'check_out', p_check_out);
end $$;
revoke all on function staff_set_checkout(uuid, date) from public, anon;
grant execute on function staff_set_checkout(uuid, date) to authenticated, service_role;
