-- Move ONE room of a stay (booked or in house) to another room type: an upgrade, or a move down. It needs a room of the new type free
-- for the nights still to come, and the room number is cleared (the old number belongs to the old type) unless a new one is given.
-- Price, chosen by the caller:
--   p_keep_price = false: the new room's price a night. A percentage discount stays; a fixed agreed price goes (it was for the old room).
--   p_keep_price = true : the guest keeps paying what they pay now (a free upgrade). It is stored as an agreed price under the new room's
--                         price, so it counts as a discount: front desk is held to the hotel's discount limit, a manager is not.
-- Payments stay as they are, so the balance shows what is still to pay. The activity log gets "room_changed".
-- Apply with: python -I -X utf8 -c "import sys; sys.path.insert(0,'execution'); import supabase_admin as s; s.run_sql(open('sql/066_upgrade_room.sql',encoding='utf-8').read())"
create or replace function staff_set_room_type(p_id uuid, p_room_type text, p_keep_price boolean default false, p_room text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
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
                            'total', (v_b.check_out - v_b.check_in) * coalesce(v_b.net_rate, 0));
end $$;
revoke all on function staff_set_room_type(uuid, text, boolean, text) from public, anon;
grant execute on function staff_set_room_type(uuid, text, boolean, text) to authenticated, service_role;
