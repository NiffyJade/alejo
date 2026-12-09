-- Several rooms on one guest, an agreed price a night, and undoing a payment (run after 044; safe to re-run).
--
--   * agreed_rate: a fixed price a night the desk agreed with the guest. Alejo works out the percentage to show, and EVERYTHING that
--     totals a stay already uses net_rate, which is now the agreed price when there is one, so the money is exact to the kobo.
--   * group_id: rooms booked together for one guest (any mix of room types). Each room is still its own booking, so availability,
--     check-in and the calendar work as before.
--   * One payment for a group is shared across its rooms, each up to what it owes (anything over stays on the first). The shares
--     carry one batch_id, so they are undone together.
--   * Undoing a payment removes it and writes who did it in the activity log. A manager or the owner can undo any payment; front
--     desk only one they recorded themselves today.

alter table bookings         add column if not exists agreed_rate numeric(12,2);
alter table bookings         add column if not exists group_id    uuid;
alter table booking_payments add column if not exists batch_id    uuid;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'bookings_agreed_rate_check') then
    alter table bookings add constraint bookings_agreed_rate_check check (agreed_rate is null or agreed_rate >= 0);
  end if;
end $$;
alter table bookings alter column net_rate set expression as (coalesce(agreed_rate, round(nightly_rate * (1 - discount_percent / 100))));
create index if not exists bookings_group_idx on bookings (group_id) where group_id is not null;
create index if not exists booking_payments_batch_idx on booking_payments (batch_id) where batch_id is not null;

-- ---------------------------------------------------------------- one room: the same function, now also taking an agreed price
drop function if exists staff_create_booking(uuid, text, text, text, date, date, text, text, boolean, numeric, text, uuid, numeric, text);
create or replace function staff_create_booking(p_hotel uuid, p_name text, p_phone text, p_room_type text, p_check_in date, p_check_out date,
                                                p_source text default 'walk-in', p_room_number text default null, p_check_in_now boolean default false,
                                                p_paid numeric default 0, p_payment_method text default null,
                                                p_guest_id uuid default null, p_discount numeric default 0, p_discount_reason text default null,
                                                p_price numeric default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_rt      room_types%rowtype;
  v_guest   guests%rowtype;
  v_booking bookings%rowtype;
  v_today   date := (now() at time zone hotel_tz(p_hotel))::date;
  v_digits  text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  v_room    text := left(nullif(trim(coalesce(p_room_number, '')), ''), 20);
  v_who     text := jwt_email();
  v_disc    numeric := coalesce(p_discount, 0);
  v_agreed  numeric;
  v_max     numeric;
  v_source  text := case when p_source in ('walk-in', 'phone', 'online', 'booking.com', 'other') then p_source else 'other' end;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  if coalesce(trim(p_name), '') = '' then return jsonb_build_object('ok', false, 'reason', 'name'); end if;
  if p_check_in is null or p_check_out is null or p_check_out <= p_check_in
     or p_check_in < v_today or p_check_out - p_check_in > 90 then
    return jsonb_build_object('ok', false, 'reason', 'dates');
  end if;
  if coalesce(p_paid, 0) < 0 then return jsonb_build_object('ok', false, 'reason', 'amount'); end if;
  if v_disc < 0 or v_disc > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if p_check_in_now and p_check_in <> v_today then return jsonb_build_object('ok', false, 'reason', 'not_today'); end if;

  select * into v_rt from room_types where hotel_id = p_hotel and active and lower(name) = lower(coalesce(p_room_type, ''));
  if not found then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;

  if p_price is not null then                                   -- an agreed price a night wins over a percentage
    if p_price < 0 or coalesce(v_rt.nightly_rate, 0) <= 0 or round(p_price, 2) > v_rt.nightly_rate then
      return jsonb_build_object('ok', false, 'reason', 'price', 'room_type', v_rt.name, 'list', coalesce(v_rt.nightly_rate, 0));
    end if;
    v_agreed := case when round(p_price, 2) < v_rt.nightly_rate then round(p_price, 2) end;
    v_disc := case when v_agreed is null then 0 else round((1 - v_agreed / v_rt.nightly_rate) * 100, 2) end;
  end if;
  if (v_disc > 0 or v_agreed is not null) and not coalesce(has_role(p_hotel, 'manager'), false) then   -- front desk may be capped (DISCOUNT_STAFF_MAX_PERCENT)
    select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = p_hotel and key = 'DISCOUNT_STAFF_MAX_PERCENT';
    if v_max is not null and v_disc > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
  end if;

  perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_rt.name));
  if rooms_free(p_hotel, v_rt.name, p_check_in, p_check_out) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_rt.name);
  end if;
  if v_room is not null and exists (
       select 1 from bookings b
       where b.hotel_id = p_hotel and b.room_number = v_room and b.status in ('booked', 'checked_in') and b.check_in < p_check_out and b.check_out > p_check_in) then
    return jsonb_build_object('ok', false, 'reason', 'room_taken');
  end if;

  if p_guest_id is not null then                                              -- a returning guest chosen from the guest search
    select * into v_guest from guests where id = p_guest_id and hotel_id = p_hotel;
    if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
    if v_guest.phone is null and length(v_digits) >= 7 then update guests set phone = norm_phone(p_phone) where id = v_guest.id; end if;
  elsif length(v_digits) >= 7 then                                              -- staff typed this number themselves, so matching an existing guest by phone is safe (it links no Telegram chat)
    select * into v_guest from guests where hotel_id = p_hotel and phone like '%' || v_digits order by created_at limit 1;
  end if;
  if v_guest.id is null then
    insert into guests (hotel_id, name, phone) values (p_hotel, left(trim(p_name), 80), norm_phone(p_phone)) returning * into v_guest;
  end if;

  insert into bookings (hotel_id, guest_id, room_type, room_number, check_in, check_out, source, created_by, status, checked_in_at,
                        discount_percent, discount_reason, discount_by, agreed_rate)
  values (p_hotel, v_guest.id, v_rt.name, v_room, p_check_in, p_check_out, v_source, v_who,
          case when p_check_in_now then 'checked_in' else 'booked' end, case when p_check_in_now then now() end,
          v_disc, case when v_disc > 0 or v_agreed is not null then nullif(left(trim(coalesce(p_discount_reason, '')), 200), '') end,
          case when v_disc > 0 or v_agreed is not null then v_who end, v_agreed)
  returning * into v_booking;

  if coalesce(p_paid, 0) > 0 then
    insert into booking_payments (hotel_id, booking_id, amount, method, recorded_by)
    values (p_hotel, v_booking.id, p_paid, coalesce(nullif(trim(p_payment_method), ''), 'recorded at booking'), v_who);
  end if;

  return jsonb_build_object('ok', true, 'booking_id', v_booking.id, 'ref', upper(left(v_booking.id::text, 8)),
    'guest_name', v_guest.name, 'room_type', v_rt.name, 'nights', p_check_out - p_check_in,
    'discount_percent', v_booking.discount_percent, 'net_rate', v_booking.net_rate, 'total', (p_check_out - p_check_in) * coalesce(v_booking.net_rate, 0));
end
$$;

-- ---------------------------------------------------------------- change a stay's discount: by percentage, or by agreed price
drop function if exists staff_set_discount(uuid, numeric, text);
create or replace function staff_set_discount(p_id uuid, p_percent numeric, p_reason text default null, p_price numeric default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b      bookings%rowtype;
  v_p      numeric := coalesce(p_percent, 0);
  v_agreed numeric;
  v_max    numeric;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if v_b.status not in ('booked', 'checked_in') then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  if p_price is not null then
    if p_price < 0 or coalesce(v_b.nightly_rate, 0) <= 0 or round(p_price, 2) > v_b.nightly_rate then
      return jsonb_build_object('ok', false, 'reason', 'price', 'room_type', v_b.room_type, 'list', coalesce(v_b.nightly_rate, 0));
    end if;
    v_agreed := case when round(p_price, 2) < v_b.nightly_rate then round(p_price, 2) end;
    v_p := case when v_agreed is null then 0 else round((1 - v_agreed / v_b.nightly_rate) * 100, 2) end;
  end if;
  if v_p < 0 or v_p > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if (v_p > 0 or v_agreed is not null) and not coalesce(has_role(v_b.hotel_id, 'manager'), false) then
    select case when value ~ '^\d+(\.\d+)?$' then value::numeric end into v_max from hotel_settings where hotel_id = v_b.hotel_id and key = 'DISCOUNT_STAFF_MAX_PERCENT';
    if v_max is not null and v_p > v_max then return jsonb_build_object('ok', false, 'reason', 'discount_limit', 'max', v_max); end if;
  end if;
  update bookings set discount_percent = v_p, agreed_rate = v_agreed,
                      discount_reason = case when v_p > 0 or v_agreed is not null then nullif(left(trim(coalesce(p_reason, '')), 200), '') end,
                      discount_by = case when v_p > 0 or v_agreed is not null then jwt_email() end
  where id = p_id returning * into v_b;
  return jsonb_build_object('ok', true, 'discount_percent', v_b.discount_percent, 'net_rate', v_b.net_rate,
                            'total', (v_b.check_out - v_b.check_in) * coalesce(v_b.net_rate, 0));
end $$;

-- a new agreed price whose percentage rounds to the same figure would otherwise leave no trace
create or replace function activity_on_agreed_price() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.agreed_rate is distinct from old.agreed_rate and new.discount_percent is not distinct from old.discount_percent then
    perform log_activity(new.hotel_id, 'discount_changed', 'booking', new.id::text,
      'Changed the price of ' || act_guest(new.guest_id) || '''s stay to ' || act_money(new.net_rate) || ' a night',
      jsonb_build_object('ref', upper(left(new.id::text, 8)), 'price', new.net_rate));
  end if;
  return null;
end $$;
drop trigger if exists activity_agreed_price on bookings;
create trigger activity_agreed_price after update of agreed_rate on bookings for each row execute function activity_on_agreed_price();

-- ---------------------------------------------------------------- one payment shared over several rooms
create or replace function spread_payment(p_ids uuid[], p_amount numeric, p_method text, p_note text, p_who text) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_batch uuid := case when array_length(p_ids, 1) > 1 then gen_random_uuid() end;
  v_left  numeric := abs(round(p_amount, 2));
  v_parts numeric[] := '{}';
  v_part  numeric;
  r       record;
begin
  for r in                                     -- what each room still owes (or, for a refund, what it has been paid), in the order given
    select greatest(0, case when p_amount > 0 then (b.check_out - b.check_in) * coalesce(b.net_rate, 0) - x.paid else x.paid end) as room
    from unnest(p_ids) with ordinality u(id, n)
    join bookings b on b.id = u.id
    cross join lateral (select coalesce(sum(p.amount), 0) as paid from booking_payments p where p.booking_id = b.id) x
    order by u.n
  loop
    v_part := least(r.room, v_left);
    v_left := v_left - v_part;
    v_parts := v_parts || v_part;
  end loop;
  v_parts[1] := v_parts[1] + v_left;           -- anything over stays on the first room

  insert into booking_payments (hotel_id, booking_id, amount, method, note, recorded_by, batch_id)
  select b.hotel_id, b.id, sign(p_amount) * v_parts[u.n], p_method, p_note, p_who, v_batch
  from unnest(p_ids) with ordinality u(id, n)
  join bookings b on b.id = u.id
  where v_parts[u.n] > 0;
end $$;

-- ---------------------------------------------------------------- several rooms, one guest, one payment: all of them or none
create or replace function staff_create_group(p_hotel uuid, p_name text, p_phone text, p_check_in date, p_check_out date, p_rooms jsonb,
                                              p_source text default 'walk-in', p_check_in_now boolean default false, p_paid numeric default 0,
                                              p_payment_method text default null, p_guest_id uuid default null, p_discount_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_line  jsonb;
  v_r     jsonb;
  v_fail  jsonb;
  v_ids   uuid[] := '{}';
  v_guest uuid := p_guest_id;
  v_total numeric := 0;
  v_count int := 0;
  v_type  text;
  v_group uuid := gen_random_uuid();
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  if jsonb_typeof(p_rooms) is distinct from 'array' or jsonb_array_length(p_rooms) = 0 then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;
  if coalesce(p_paid, 0) < 0 then return jsonb_build_object('ok', false, 'reason', 'amount'); end if;
  for v_line in select value from jsonb_array_elements(p_rooms) loop
    if coalesce(v_line ->> 'qty', '') !~ '^[0-9]{1,2}$' or (v_line ->> 'qty')::int < 1 then return jsonb_build_object('ok', false, 'reason', 'room_number_of'); end if;
    v_count := v_count + (v_line ->> 'qty')::int;
  end loop;
  if v_count > 30 then return jsonb_build_object('ok', false, 'reason', 'room_number_of'); end if;

  -- every room lock first, in name order (as website_book does), so two large bookings never deadlock
  for v_type in select distinct rt.name from jsonb_array_elements(p_rooms) x
                join room_types rt on rt.hotel_id = p_hotel and rt.active and lower(rt.name) = lower(x ->> 'type') order by rt.name loop
    perform pg_advisory_xact_lock(hashtext('room:' || p_hotel::text || ':' || v_type));
  end loop;

  begin
    for v_line in select value from jsonb_array_elements(p_rooms) loop
      for i in 1 .. (v_line ->> 'qty')::int loop
        v_r := staff_create_booking(p_hotel, p_name, p_phone, v_line ->> 'type', p_check_in, p_check_out, p_source, null, p_check_in_now, 0, null,
                                    v_guest, coalesce((v_line ->> 'discount')::numeric, 0), p_discount_reason, (v_line ->> 'price')::numeric);
        if not coalesce((v_r ->> 'ok')::boolean, false) then
          v_fail := v_r || jsonb_build_object('room_type', coalesce(v_r ->> 'room_type', v_line ->> 'type'));
          raise exception using errcode = 'AL001';                       -- undo the rooms already entered
        end if;
        v_ids := v_ids || (v_r ->> 'booking_id')::uuid;
        v_total := v_total + (v_r ->> 'total')::numeric;
        if v_guest is null then select guest_id into v_guest from bookings where id = v_ids[1]; end if;
      end loop;
    end loop;
  exception when sqlstate 'AL001' then
    return v_fail;
  end;

  if array_length(v_ids, 1) > 1 then update bookings set group_id = v_group where id = any(v_ids); end if;
  if coalesce(p_paid, 0) > 0 then
    perform spread_payment(v_ids, p_paid, coalesce(left(nullif(trim(coalesce(p_payment_method, '')), ''), 40), 'recorded at booking'), null, jwt_email());
  end if;

  return jsonb_build_object('ok', true, 'booking_id', v_ids[1], 'ref', upper(left(v_ids[1]::text, 8)), 'ids', to_jsonb(v_ids),
    'guest_name', (select name from guests where id = v_guest), 'rooms', array_length(v_ids, 1), 'nights', p_check_out - p_check_in, 'total', v_total);
end $$;

-- money for all the rooms of a booking at once (rooms booked together, or one website booking)
create or replace function staff_record_group_payment(p_id uuid, p_amount numeric, p_method text default null, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_b   bookings%rowtype;
  v_ids uuid[];
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_amount is null or round(p_amount, 2) = 0 or abs(p_amount) > 100000000 then return jsonb_build_object('ok', false, 'reason', 'amount'); end if;
  select * into v_b from bookings where id = p_id and is_hotel_staff(hotel_id);
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  select array_agg(id order by (id <> p_id), created_at, id) into v_ids from bookings
   where hotel_id = v_b.hotel_id and (id = p_id or (status <> 'cancelled' and (group_id = v_b.group_id or web_ref = v_b.web_ref)));
  perform 1 from bookings where id = any(v_ids) order by id for update;        -- two people paying at once do not both fill the same room
  perform spread_payment(v_ids, p_amount, left(nullif(trim(coalesce(p_method, '')), ''), 40), left(nullif(trim(coalesce(p_note, '')), ''), 200), jwt_email());
  return jsonb_build_object('ok', true, 'rooms', array_length(v_ids, 1),
    'total_paid', (select coalesce(sum(amount), 0) from booking_payments where booking_id = any(v_ids)));
end $$;

-- ---------------------------------------------------------------- undoing a payment that was recorded by mistake
create or replace function staff_undo_payment(p_payment_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_p   booking_payments%rowtype;
  v_b   bookings%rowtype;
  v_sum numeric;
  v_n   int;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_p from booking_payments where id = p_payment_id and is_hotel_staff(hotel_id) for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not coalesce(has_role(v_p.hotel_id, 'manager'), false)
     and (v_p.recorded_by is distinct from jwt_email()
          or (v_p.created_at at time zone hotel_tz(v_p.hotel_id))::date <> (now() at time zone hotel_tz(v_p.hotel_id))::date) then
    return jsonb_build_object('ok', false, 'reason', 'undo_not_yours');
  end if;
  select sum(amount), count(*) into v_sum, v_n from booking_payments where id = v_p.id or (batch_id = v_p.batch_id and hotel_id = v_p.hotel_id);
  delete from booking_payments where id = v_p.id or (batch_id = v_p.batch_id and hotel_id = v_p.hotel_id);
  select * into v_b from bookings where id = v_p.booking_id;
  perform log_activity(v_p.hotel_id, 'payment_removed', 'booking', v_p.booking_id::text,
    'Undid a ' || case when v_sum < 0 then 'refund of ' else 'payment of ' end || act_money(abs(v_sum))
      || ' (' || coalesce(nullif(v_p.method, ''), 'method not recorded') || ', recorded by ' || coalesce(nullif(v_p.recorded_by, ''), 'the system') || ') for '
      || act_guest(v_b.guest_id) || case when v_n > 1 then ', ' || v_n || ' rooms' else ', ' || v_b.room_type end || ', ' || act_day(v_b.check_in) || ' to ' || act_day(v_b.check_out),
    jsonb_build_object('amount', v_sum, 'method', v_p.method, 'recorded_by', v_p.recorded_by, 'recorded_at', v_p.created_at));
  return jsonb_build_object('ok', true, 'amount', v_sum, 'rooms', v_n);
end $$;

create or replace function staff_undo_service_payment(p_payment_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_p service_payments%rowtype;
  v_b service_bookings%rowtype;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into v_p from service_payments where id = p_payment_id and is_hotel_staff(hotel_id);
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if not coalesce(has_role(v_p.hotel_id, 'manager'), false)
     and (v_p.recorded_by is distinct from jwt_email()
          or (v_p.created_at at time zone hotel_tz(v_p.hotel_id))::date <> (now() at time zone hotel_tz(v_p.hotel_id))::date) then
    return jsonb_build_object('ok', false, 'reason', 'undo_not_yours');
  end if;
  select * into v_b from service_bookings where id = v_p.booking_id for update;
  if coalesce((select sum(amount) from service_payments where booking_id = v_b.id and id <> v_p.id), 0) < 0 then
    return jsonb_build_object('ok', false, 'reason', 'undo_refund_first');     -- the total paid never goes below zero
  end if;
  delete from service_payments where id = v_p.id;
  update service_bookings set paid = coalesce((select sum(amount) from service_payments where booking_id = v_b.id), 0) where id = v_b.id;
  perform log_activity(v_p.hotel_id, 'payment_removed', 'service', v_b.id::text,
    'Undid a ' || case when v_p.amount < 0 then 'refund of ' else 'payment of ' end || act_money(abs(v_p.amount))
      || ' (' || coalesce(nullif(v_p.method, ''), 'method not recorded') || ', recorded by ' || coalesce(nullif(v_p.recorded_by, ''), 'the system') || ') for ' || v_b.customer_name,
    jsonb_build_object('amount', v_p.amount, 'method', v_p.method, 'recorded_by', v_p.recorded_by, 'recorded_at', v_p.created_at));
  return jsonb_build_object('ok', true, 'amount', v_p.amount);
end $$;

-- ---------------------------------------------------------------- the unpaid-website-booking reminder totals the same price as the dashboard
do $$
declare def text; patched text;
begin
  def := pg_get_functiondef('bank_transfer_due(uuid)'::regprocedure);
  patched := replace(def, 'sum(coalesce(b.nightly_rate, 0) * (b.check_out - b.check_in) * (1 - b.discount_percent / 100)) as money',
                          'sum(coalesce(b.net_rate, 0) * (b.check_out - b.check_in)) as money');
  if patched = def and position('coalesce(b.net_rate, 0) * (b.check_out - b.check_in)' in def) = 0 then
    raise exception 'could not update bank_transfer_due';
  end if;
  execute patched;
end $$;

-- ---------------------------------------------------------------- who may call what
do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('staff_create_booking', 'staff_set_discount', 'staff_create_group', 'staff_record_group_payment',
                             'staff_undo_payment', 'staff_undo_service_payment') loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('spread_payment', 'activity_on_agreed_price') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;
