-- Move the check-out day of EVERY room of one booking (the rooms booked together: same group_id, or the same website reference) to one
-- chosen day. Each room goes by the same rules as staff_set_checkout (sql/058). All or nothing: if any room cannot move, none do, and the
-- answer names the first room that could not. Rooms already checked out or cancelled are left alone.
create or replace function staff_set_checkout_all(p_id uuid, p_check_out date)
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
      v_r := staff_set_checkout(v_one, p_check_out);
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
  return jsonb_build_object('ok', true, 'rooms', v_rooms, 'nights_changed', v_nights, 'check_out', p_check_out);
end $$;
revoke all on function staff_set_checkout_all(uuid, date) from public, anon;
grant execute on function staff_set_checkout_all(uuid, date) to authenticated, service_role;
