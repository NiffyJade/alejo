-- Cancelling and deleting bookings (manager, owner, admin), with Earnings following along.
--   cancel  a real cancellation: the stay's value leaves Earnings; money paid is either refunded (recorded as a refund) or kept.
--   delete  a booking made by mistake: it is removed with its payments, as if it never existed. The activity log keeps a full copy.
-- Both work for one room or for all rooms booked together.

-- the rooms booked with this one (sql/045 group, or one website booking), this one first
create or replace function booking_set(p_id uuid, p_all boolean) returns uuid[]
language sql stable set search_path = public as $$
  select array_agg(x.id order by (x.id <> p_id), x.created_at, x.id)
    from bookings b
    join bookings x on x.hotel_id = b.hotel_id and (x.id = b.id or (coalesce(p_all, false) and (x.group_id = b.group_id or x.web_ref = b.web_ref)))
   where b.id = p_id
$$;

-- ---------------------------------------------------------------- cancel a stay
drop function if exists staff_cancel_booking(uuid, text);
create or replace function staff_cancel_booking(p_id uuid, p_reason text default null, p_refund boolean default false, p_all boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b        bookings%rowtype;
  v_ids      uuid[];
  v_id       uuid;
  v_m        record;
  v_left     numeric;
  v_part     numeric;
  v_batch    uuid := gen_random_uuid();
  v_refunded numeric := 0;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not coalesce(has_role(v_b.hotel_id, 'manager'), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  if v_b.status = 'cancelled'   then return jsonb_build_object('ok', false, 'reason', 'already'); end if;
  if v_b.status = 'checked_in'  then return jsonb_build_object('ok', false, 'reason', 'in_house'); end if;
  if v_b.status = 'checked_out' then return jsonb_build_object('ok', false, 'reason', 'done'); end if;

  -- with "all rooms", those already checked in or finished are left as they are
  select array_agg(id order by id) into v_ids from (
    select id from bookings where id = any(booking_set(p_id, p_all)) and status = 'booked' order by id for update) s;

  foreach v_id in array v_ids loop
    if coalesce(p_refund, false) then
      select coalesce(sum(amount), 0) into v_left from booking_payments where booking_id = v_id;
      -- give it back the way it came in, so Earnings by payment method stays right
      for v_m in select method, sum(amount) as amount from booking_payments where booking_id = v_id group by method having sum(amount) > 0 order by sum(amount) desc loop
        exit when v_left <= 0;
        v_part := least(v_m.amount, v_left);
        insert into booking_payments (hotel_id, booking_id, amount, method, note, recorded_by, batch_id)
        values (v_b.hotel_id, v_id, -v_part, v_m.method, 'refunded on cancellation', jwt_email(), v_batch);
        v_left := v_left - v_part;
        v_refunded := v_refunded + v_part;
      end loop;
    end if;
    update bookings set status = 'cancelled', cancelled_at = now(), cancelled_by = jwt_email(),
           cancel_reason = left(nullif(trim(coalesce(p_reason, '')), ''), 200)
    where id = v_id;
  end loop;

  return jsonb_build_object('ok', true, 'ref', upper(left(p_id::text, 8)), 'rooms', array_length(v_ids, 1), 'refunded', v_refunded,
    'kept', (select coalesce(sum(amount), 0) from booking_payments where booking_id = any(v_ids)));
end $$;

-- ---------------------------------------------------------------- cancel a service booking
drop function if exists staff_cancel_service_booking(uuid, text);
create or replace function staff_cancel_service_booking(p_id uuid, p_reason text default null, p_refund boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b        service_bookings%rowtype;
  v_m        record;
  v_left     numeric;
  v_part     numeric;
  v_refunded numeric := 0;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from service_bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not coalesce(has_role(v_b.hotel_id, 'manager'), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  if v_b.status = 'cancelled' then return jsonb_build_object('ok', false, 'reason', 'already'); end if;
  if coalesce(p_refund, false) then
    select coalesce(sum(amount), 0) into v_left from service_payments where booking_id = p_id;
    for v_m in select method, sum(amount) as amount from service_payments where booking_id = p_id group by method having sum(amount) > 0 order by sum(amount) desc loop
      exit when v_left <= 0;
      v_part := least(v_m.amount, v_left);
      insert into service_payments (hotel_id, booking_id, amount, method, note, recorded_by)
      values (v_b.hotel_id, p_id, -v_part, v_m.method, 'refunded on cancellation', jwt_email());
      v_left := v_left - v_part;
      v_refunded := v_refunded + v_part;
    end loop;
  end if;
  update service_bookings set status = 'cancelled', cancelled_at = now(), cancelled_by = jwt_email(), cancel_reason = left(nullif(trim(coalesce(p_reason, '')), ''), 200),
         paid = greatest(0, coalesce((select sum(amount) from service_payments where booking_id = p_id), 0))
  where id = p_id;
  return jsonb_build_object('ok', true, 'ref', upper(left(p_id::text, 8)), 'refunded', v_refunded,
    'kept', (select coalesce(sum(amount), 0) from service_payments where booking_id = p_id));
end $$;

-- ---------------------------------------------------------------- delete a stay
create or replace function staff_delete_booking(p_id uuid, p_all boolean default false, p_reason text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b      bookings%rowtype;
  v_x      bookings%rowtype;
  v_ids    uuid[];
  v_paid   numeric;
  v_total  numeric := 0;
  v_n      int := 0;
  v_why    text := left(nullif(trim(coalesce(p_reason, '')), ''), 200);
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not coalesce(has_role(v_b.hotel_id, 'manager'), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  v_ids := booking_set(p_id, p_all);

  for v_x in select * from bookings where id = any(v_ids) order by id for update loop
    select coalesce(sum(amount), 0) into v_paid from booking_payments where booking_id = v_x.id;
    -- a full copy goes in the activity log first, so a booking deleted by mistake can be put back
    perform log_activity(v_x.hotel_id, 'booking_deleted', 'booking', v_x.id::text,
      'Deleted the booking of ' || act_guest(v_x.guest_id) || ', ' || v_x.room_type || ', ' || act_day(v_x.check_in) || ' to ' || act_day(v_x.check_out)
        || ' (' || replace(v_x.status, '_', ' ') || ')'
        || case when v_paid <> 0 then ', ' || act_money(v_paid) || ' of payments taken off Earnings' else '' end
        || coalesce(': ' || v_why, ''),
      jsonb_build_object('ref', upper(left(v_x.id::text, 8)), 'booking', to_jsonb(v_x),
        'payments', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at) from booking_payments p where p.booking_id = v_x.id), '[]'::jsonb)));
    -- Booking.com's own count went down when it sold the room: give it back, as a cancellation does
    if v_x.source = 'booking.com' and v_x.status in ('booked', 'checked_in') then
      update ota_counts set rooms = rooms + 1, told_at = now()
      where hotel_id = v_x.hotel_id and channel = 'booking.com' and room_type = v_x.room_type and night >= v_x.check_in and night < v_x.check_out;
    end if;
    delete from bookings where id = v_x.id;                        -- its payments go with it
    v_total := v_total + v_paid;
    v_n := v_n + 1;
  end loop;

  return jsonb_build_object('ok', true, 'ref', upper(left(p_id::text, 8)), 'rooms', v_n, 'removed', v_total);
end $$;

-- ---------------------------------------------------------------- delete a service booking
create or replace function staff_delete_service_booking(p_id uuid, p_reason text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b    service_bookings%rowtype;
  v_paid numeric;
  v_why  text := left(nullif(trim(coalesce(p_reason, '')), ''), 200);
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from service_bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not coalesce(has_role(v_b.hotel_id, 'manager'), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  select coalesce(sum(amount), 0) into v_paid from service_payments where booking_id = p_id;
  perform log_activity(v_b.hotel_id, 'booking_deleted', 'service', v_b.id::text,
    'Deleted ' || v_b.customer_name || '''s booking of ' || coalesce((select name from hotel_services where id = v_b.service_id), 'a service') || ' on ' || act_day(v_b.starts_on)
      || case when v_paid <> 0 then ', ' || act_money(v_paid) || ' of payments taken off Earnings' else '' end
      || coalesce(': ' || v_why, ''),
    jsonb_build_object('ref', upper(left(v_b.id::text, 8)), 'booking', to_jsonb(v_b),
      'payments', coalesce((select jsonb_agg(to_jsonb(p) order by p.created_at) from service_payments p where p.booking_id = v_b.id), '[]'::jsonb)));
  delete from service_bookings where id = p_id;
  return jsonb_build_object('ok', true, 'ref', upper(left(p_id::text, 8)), 'removed', v_paid);
end $$;

-- ---------------------------------------------------------------- who may call what
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('staff_cancel_booking', 'staff_cancel_service_booking', 'staff_delete_booking', 'staff_delete_service_booking') loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
  revoke execute on function booking_set(uuid, boolean) from public, anon, authenticated;
  grant execute on function booking_set(uuid, boolean) to service_role;
end $$;
