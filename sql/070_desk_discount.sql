-- A discount or an agreed price when taking payment from the desk queue (run after 068; safe to re-run).
--
-- "Take payment" on a guest from the desk form now has the same price boxes as New booking. Each room line in p_rooms may carry
-- "price" (an agreed price a night) or "discount" (percent off), and p_discount_reason says why. The create functions apply the
-- usual rules: never above the list price, and the front desk stays within DISCOUNT_STAFF_MAX_PERCENT. Calls without these still work.

drop function if exists staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean, date);

create or replace function staff_desk_check_in(p_id uuid, p_rooms jsonb, p_nights int, p_paid numeric default 0, p_method text default null,
                                               p_room_number text default null, p_check_in_now boolean default true, p_check_in date default null,
                                               p_discount_reason text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d   desk_requests%rowtype;
  t   date;
  ci  date;
  now_in boolean;
  r   jsonb;
  qty int := 0;
  x   jsonb;
begin
  select * into d from desk_requests where id = p_id for update;          -- two people pressing at once: the second finds it done
  if not found or not is_hotel_staff(d.hotel_id) then raise exception 'not allowed' using errcode = '42501'; end if;
  if d.status <> 'waiting' then return jsonb_build_object('ok', false, 'reason', 'desk_gone'); end if;
  if p_nights is null or p_nights not between 1 and 90 then return jsonb_build_object('ok', false, 'reason', 'dates'); end if;
  if jsonb_typeof(p_rooms) is distinct from 'array' or jsonb_array_length(p_rooms) = 0 then return jsonb_build_object('ok', false, 'reason', 'room_type'); end if;
  for x in select value from jsonb_array_elements(p_rooms) loop
    if coalesce(x ->> 'qty', '') !~ '^[0-9]{1,2}$' or (x ->> 'qty')::int < 1 then return jsonb_build_object('ok', false, 'reason', 'room_number_of'); end if;
    qty := qty + (x ->> 'qty')::int;
  end loop;
  t := (now() at time zone hotel_tz(d.hotel_id))::date;
  ci := coalesce(p_check_in, t);
  now_in := coalesce(p_check_in_now, false) and ci <= t;                  -- someone arriving later is booked, not checked in

  if qty = 1 then
    r := staff_create_booking(d.hotel_id, d.name, d.phone, p_rooms -> 0 ->> 'type', ci, ci + p_nights, 'walk-in', p_room_number,
                              now_in, coalesce(p_paid, 0), p_method, null, coalesce((p_rooms -> 0 ->> 'discount')::numeric, 0), p_discount_reason,
                              (p_rooms -> 0 ->> 'price')::numeric);
  else
    r := staff_create_group(d.hotel_id, d.name, d.phone, ci, ci + p_nights, p_rooms, 'walk-in', now_in,
                            coalesce(p_paid, 0), p_method, null, p_discount_reason);
  end if;
  if coalesce((r ->> 'ok')::boolean, false) then
    update desk_requests set status = 'done', handled_at = now(), handled_by = jwt_email(), booking_id = (r ->> 'booking_id')::uuid
     where id = d.id;
  end if;
  return r;
end $$;

revoke all on function staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean, date, text) from public, anon;
grant execute on function staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean, date, text) to authenticated, service_role;
