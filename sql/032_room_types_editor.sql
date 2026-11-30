-- Rooms in Settings: a hotel's managers and owner edit their own room types (run after 031; safe to re-run).
--
-- room_types stays read-only for the dashboard; every change goes through the two functions below, which check the person is a
-- manager or the owner of THAT hotel and keep everything that hangs off a room type's name consistent:
--   * rename: bookings, the bot's half-finished bookings (booking_drafts) and the Booking.com counts (ota_counts) move to the new name;
--     blocked rooms follow by themselves (room_blocks has ON UPDATE CASCADE). Bookings keep the price they were sold at (sql/029).
--   * fewer rooms: refused when some future night already has more rooms booked or blocked than the new number (the night is named).
--   * price: applies to new bookings only (each booking stores its own nightly_rate).
--   * remove: only a room type that has never been booked or blocked; otherwise switch it off (it stops being sold, nothing is lost).

alter table room_types add column if not exists updated_at timestamptz;
alter table room_types add column if not exists updated_by text;

-- the price-stamp trigger from 029, unchanged except that a rename (a session flag set below) never re-prices existing bookings
create or replace function bookings_stamp_rate() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' and new.nightly_rate is not null then return new; end if;
  if tg_op = 'UPDATE' and new.room_type is not distinct from old.room_type then return new; end if;
  if tg_op = 'UPDATE' and current_setting('alejo.renaming_room_type', true) = 'on' then return new; end if;   -- same room type, new name
  new.nightly_rate := (select rt.nightly_rate from room_types rt where rt.hotel_id = new.hotel_id and rt.name = new.room_type);
  return new;
end $$;

-- add (p_old_name null) or change a room type
create or replace function manager_save_room_type(p_hotel uuid, p_old_name text, p_name text, p_total int, p_rate numeric,
                                                  p_description text default null, p_active boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_name  text := trim(coalesce(p_name, ''));
  v_today date := (now() at time zone hotel_tz(p_hotel))::date;
  v_night date;
  v_used  int;
begin
  if not coalesce(has_role(p_hotel, 'manager'), false) then
    raise exception 'Only a manager or the owner can change rooms.' using errcode = '42501';
  end if;
  if length(v_name) < 1 or length(v_name) > 60 then return jsonb_build_object('ok', false, 'reason', 'room_name'); end if;
  if p_total is null or p_total < 0 or p_total > 2000 then return jsonb_build_object('ok', false, 'reason', 'room_count'); end if;
  if p_rate is null or p_rate < 0 or p_rate > 100000000 then return jsonb_build_object('ok', false, 'reason', 'room_price'); end if;
  if exists (select 1 from room_types where hotel_id = p_hotel and lower(name) = lower(v_name)
             and (p_old_name is null or name <> p_old_name)) then
    return jsonb_build_object('ok', false, 'reason', 'room_name_taken', 'room_type', v_name);
  end if;

  if p_old_name is null then
    insert into room_types (hotel_id, name, total_rooms, nightly_rate, description, active, updated_at, updated_by)
    values (p_hotel, v_name, p_total, p_rate, nullif(trim(coalesce(p_description, '')), ''), coalesce(p_active, true), now(), jwt_email());
    return jsonb_build_object('ok', true, 'name', v_name, 'added', true);
  end if;

  perform 1 from room_types where hotel_id = p_hotel and name = p_old_name for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;

  -- never fewer rooms than are already booked or blocked on a coming night
  select x.night, x.used into v_night, v_used
  from (select d::date as night,
               (select count(*) from bookings b where b.hotel_id = p_hotel and b.room_type = p_old_name and b.status in ('booked', 'checked_in')
                  and b.check_in <= d::date and b.check_out > d::date)
             + coalesce((select sum(rb.rooms) from room_blocks rb where rb.hotel_id = p_hotel and rb.room_type = p_old_name
                  and rb.start_date <= d::date and rb.end_date > d::date), 0) as used
        from generate_series(v_today::timestamp, (v_today + 730)::timestamp, interval '1 day') d) x
  where x.used > p_total
  order by x.used desc, x.night
  limit 1;
  if v_night is not null then
    return jsonb_build_object('ok', false, 'reason', 'below_booked', 'night', v_night, 'used', v_used, 'room_type', p_old_name);
  end if;

  if v_name <> p_old_name then
    perform set_config('alejo.renaming_room_type', 'on', true);
    update room_types     set name = v_name      where hotel_id = p_hotel and name = p_old_name;       -- room_blocks follow (cascade)
    update bookings       set room_type = v_name where hotel_id = p_hotel and room_type = p_old_name;
    update booking_drafts set room_type = v_name where hotel_id = p_hotel and room_type = p_old_name;
    update ota_counts     set room_type = v_name where hotel_id = p_hotel and room_type = p_old_name;
    perform set_config('alejo.renaming_room_type', 'off', true);
  end if;
  update room_types set total_rooms = p_total, nightly_rate = p_rate, description = nullif(trim(coalesce(p_description, '')), ''),
                        active = coalesce(p_active, true), updated_at = now(), updated_by = jwt_email()
  where hotel_id = p_hotel and name = v_name;
  return jsonb_build_object('ok', true, 'name', v_name, 'renamed', v_name <> p_old_name);
end $$;

-- remove a room type that was never used; anything with bookings or blocks is switched off instead
create or replace function manager_remove_room_type(p_hotel uuid, p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not coalesce(has_role(p_hotel, 'manager'), false) then
    raise exception 'Only a manager or the owner can change rooms.' using errcode = '42501';
  end if;
  if not exists (select 1 from room_types where hotel_id = p_hotel and name = p_name) then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  if exists (select 1 from bookings where hotel_id = p_hotel and room_type = p_name)
     or exists (select 1 from room_blocks where hotel_id = p_hotel and room_type = p_name) then
    return jsonb_build_object('ok', false, 'reason', 'in_use', 'room_type', p_name);
  end if;
  delete from ota_counts where hotel_id = p_hotel and room_type = p_name;
  delete from booking_drafts where hotel_id = p_hotel and room_type = p_name;
  delete from room_types where hotel_id = p_hotel and name = p_name;
  return jsonb_build_object('ok', true);
end $$;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('manager_save_room_type', 'manager_remove_room_type') loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname = 'bookings_stamp_rate' loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
  end loop;
end $$;
