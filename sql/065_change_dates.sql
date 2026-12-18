-- Change the CHECK-IN day, the CHECK-OUT day, or both, of one room of a stay that is booked or in house (sql/058 moved only the check-out).
-- It works on one room of a booking of several rooms, or on every room of it (staff_set_dates_all). A date left null stays as it is.
-- The price follows the nights, at the rate the stay was sold at; payments stay as they are. Only the NEW nights need a room of that type
-- free (and the room number free); nights the stay already had are never checked again. A changed check-in day starts the arrival
-- reminders again for the new day. The activity log already writes "Changed the dates of ..." (activity_on_booking).
-- Apply with: python -I -X utf8 -c "import sys; sys.path.insert(0,'execution'); import supabase_admin as s; s.run_sql(open('sql/065_change_dates.sql',encoding='utf-8').read())"
create or replace function staff_set_dates(p_id uuid, p_check_in date default null, p_check_out date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_b     bookings%rowtype;
  v_today date;
  v_in    date;
  v_out   date;
  v_a1    date;   -- first new stretch: before the old check-in
  v_a2    date;
  v_b1    date;   -- second new stretch: after the old check-out
  v_b2    date;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if v_b.status not in ('booked', 'checked_in') then return jsonb_build_object('ok', false, 'reason', 'done'); end if;
  v_today := (now() at time zone hotel_tz(v_b.hotel_id))::date;
  v_in  := coalesce(p_check_in,  v_b.check_in);
  v_out := coalesce(p_check_out, v_b.check_out);
  if v_out <= v_in or v_out - v_in > 90
     or (v_in  <> v_b.check_in  and (v_in < v_today - 7 or (v_b.status = 'checked_in' and v_in > v_today)))      -- a guest who is here arrived today or before
     or (v_out <> v_b.check_out and v_b.status = 'checked_in' and v_out < v_today) then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if v_in = v_b.check_in and v_out = v_b.check_out then
    return jsonb_build_object('ok', true, 'nights_changed', 0, 'check_in', v_b.check_in, 'check_out', v_b.check_out);
  end if;

  -- the nights this stay does not have yet: [v_in, least(v_out, old check-in)) and [greatest(v_in, old check-out), v_out)
  if v_in < v_b.check_in then v_a1 := v_in; v_a2 := least(v_out, v_b.check_in); end if;
  if v_out > v_b.check_out then v_b1 := greatest(v_in, v_b.check_out); v_b2 := v_out; end if;
  if v_a1 is not null or v_b1 is not null then
    perform pg_advisory_xact_lock(hashtext('room:' || v_b.hotel_id::text || ':' || v_b.room_type));   -- same lock as every way of booking
    if (v_a1 is not null and coalesce(rooms_free(v_b.hotel_id, v_b.room_type, v_a1, v_a2, v_b.id), 0) < 1)
       or (v_b1 is not null and coalesce(rooms_free(v_b.hotel_id, v_b.room_type, v_b1, v_b2, v_b.id), 0) < 1) then
      return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_b.room_type);
    end if;
    if v_b.room_number is not null and exists (
         select 1 from bookings b
         where b.hotel_id = v_b.hotel_id and b.id <> p_id and b.room_number = v_b.room_number and b.status in ('booked', 'checked_in')
           and ((v_a1 is not null and b.check_in < v_a2 and b.check_out > v_a1) or (v_b1 is not null and b.check_in < v_b2 and b.check_out > v_b1))) then
      return jsonb_build_object('ok', false, 'reason', 'room_taken');
    end if;
  end if;

  update bookings set check_in = v_in, check_out = v_out,
         reminder_sent_at      = case when v_in <> v_b.check_in and status = 'booked' then null else reminder_sent_at end,        -- "arriving tomorrow" and the
         arrival_check_sent_at = case when v_in <> v_b.check_in and status = 'booked' then null else arrival_check_sent_at end,   -- arrival check are for the new day
         checkout_reminder_sent_at = case when v_out <> v_b.check_out and status = 'checked_in' then null else checkout_reminder_sent_at end
   where id = p_id;
  return jsonb_build_object('ok', true, 'nights_changed', (v_out - v_in) - (v_b.check_out - v_b.check_in), 'check_in', v_in, 'check_out', v_out);
end $$;
revoke all on function staff_set_dates(uuid, date, date) from public, anon;
grant execute on function staff_set_dates(uuid, date, date) to authenticated, service_role;

-- The same change for EVERY room of one booking (the rooms booked together: same group_id, or the same website reference). All or nothing:
-- if any room cannot move, none do, and the answer names the first room that could not. Rooms already checked out or cancelled are left alone.
create or replace function staff_set_dates_all(p_id uuid, p_check_in date default null, p_check_out date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_b      bookings%rowtype;
  v_ids    uuid[];
  v_one    uuid;
  v_r      jsonb;
  v_detail text;
  v_rooms  int := 0;
  v_nights int := 0;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id);
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  select array_agg(id order by check_in, id) into v_ids from bookings
   where hotel_id = v_b.hotel_id and status in ('booked', 'checked_in')
     and (id = v_b.id or (v_b.group_id is not null and group_id = v_b.group_id) or (v_b.web_ref is not null and web_ref = v_b.web_ref));
  if v_ids is null or not (p_id = any(v_ids)) then return jsonb_build_object('ok', false, 'reason', 'done'); end if;
  begin
    foreach v_one in array v_ids loop
      v_r := staff_set_dates(v_one, p_check_in, p_check_out);
      if v_r->>'ok' <> 'true' then
        raise exception 'room_failed' using detail = (v_r || jsonb_build_object('id', v_one))::text;      -- undoes the rooms already moved
      end if;
      v_rooms := v_rooms + 1; v_nights := v_nights + (v_r->>'nights_changed')::int;
    end loop;
  exception when others then
    if sqlerrm <> 'room_failed' then raise; end if;
    get stacked diagnostics v_detail = pg_exception_detail;
    return v_detail::jsonb || jsonb_build_object('rooms_in_booking', coalesce(array_length(v_ids, 1), 0));   -- ok false, reason, id, room_type
  end;
  return jsonb_build_object('ok', true, 'rooms', v_rooms, 'nights_changed', v_nights, 'check_in', p_check_in, 'check_out', p_check_out);
end $$;
revoke all on function staff_set_dates_all(uuid, date, date) from public, anon;
grant execute on function staff_set_dates_all(uuid, date, date) to authenticated, service_role;
