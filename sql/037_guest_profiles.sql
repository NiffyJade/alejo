-- Guest profiles: find a returning guest by name or phone, see their history, keep notes (run after 036; safe to re-run).
--
-- A guest is already a row (guests); this gives front desk three things:
--   * staff_find_guests: type part of a name or phone number and get the matching guests with how many stays they have had, when they
--     were last here, the room type they usually take and what they have spent. With nothing typed it lists the most recent guests.
--   * staff_guest_profile: one guest with their last stays (price, discount, paid, who booked it).
--   * staff_save_guest: fix the name or phone, keep notes ("likes a quiet room", "company account") and a usual discount that fills the
--     New booking form for them. A phone number already used by another guest of the hotel is refused, so guests are not split in two.
-- Booking a returning guest is staff_create_booking with p_guest_id (036). Guests are per hotel; nothing here crosses hotels.

alter table guests add column if not exists notes          text;
alter table guests add column if not exists usual_discount numeric(5,2) not null default 0;
alter table guests add column if not exists updated_at     timestamptz;
alter table guests add column if not exists updated_by     text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'guests_usual_discount_check') then
    alter table guests add constraint guests_usual_discount_check check (usual_discount >= 0 and usual_discount <= 100);
  end if;
end $$;

create or replace function staff_find_guests(p_hotel uuid, p_q text default '', p_limit int default 20) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_q      text := trim(coalesce(p_q, ''));
  v_digits text := regexp_replace(coalesce(p_q, ''), '\D', '', 'g');
  v_tail   text := regexp_replace(v_digits, '^0+', '');
  v_today  date := (now() at time zone hotel_tz(p_hotel))::date;
  v_out    jsonb;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(x order by (x->>'last_in') desc nulls last, x->>'name'), '[]'::jsonb) into v_out
  from (
    select jsonb_build_object(
      'id', g.id, 'name', g.name, 'phone', g.phone, 'notes', g.notes, 'usual_discount', g.usual_discount, 'telegram', g.telegram_chat_id is not null,
      'stays', (select count(*) from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel and b.status <> 'cancelled'),
      'upcoming', (select count(*) from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel and b.status in ('booked', 'checked_in') and b.check_out >= v_today),
      'last_in', (select max(b.check_in) from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel and b.status <> 'cancelled'),
      'last_room_type', (select b.room_type from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel and b.status <> 'cancelled' order by b.check_in desc, b.created_at desc limit 1),
      'spent', (select coalesce(sum(p.amount), 0) from booking_payments p join bookings b on b.id = p.booking_id where b.guest_id = g.id and b.hotel_id = p_hotel)
    ) as x
    from guests g
    where g.hotel_id = p_hotel
      and (v_q = ''
           or g.name ilike '%' || replace(replace(v_q, '%', ''), '_', '') || '%'
           or (length(v_tail) >= 3 and regexp_replace(coalesce(g.phone, ''), '\D', '', 'g') like '%' || v_tail || '%'))
    order by (select max(b.check_in) from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel) desc nulls last, g.name
    limit greatest(1, least(coalesce(p_limit, 20), 50))
  ) t;
  return v_out;
end $$;

create or replace function staff_guest_profile(p_hotel uuid, p_guest uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare g guests%rowtype; v jsonb;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into g from guests where id = p_guest and hotel_id = p_hotel;
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  select jsonb_build_object(
    'ok', true,
    'guest', jsonb_build_object('id', g.id, 'name', g.name, 'phone', g.phone, 'notes', g.notes, 'usual_discount', g.usual_discount,
                                'telegram', g.telegram_chat_id is not null, 'since', g.created_at),
    'totals', jsonb_build_object(
      'stays', count(*) filter (where b.status <> 'cancelled'),
      'nights', coalesce(sum(b.check_out - b.check_in) filter (where b.status <> 'cancelled'), 0),
      'spent', (select coalesce(sum(p.amount), 0) from booking_payments p join bookings bb on bb.id = p.booking_id where bb.guest_id = g.id and bb.hotel_id = p_hotel),
      'discounts', coalesce(sum((b.check_out - b.check_in) * (coalesce(b.nightly_rate, 0) - coalesce(b.net_rate, b.nightly_rate, 0))) filter (where b.status <> 'cancelled'), 0)),
    'stays', coalesce((select jsonb_agg(jsonb_build_object(
        'id', s.id, 'ref', upper(left(s.id::text, 8)), 'room_type', s.room_type, 'room_number', s.room_number, 'check_in', s.check_in, 'check_out', s.check_out,
        'status', s.status, 'source', s.source, 'booked_by', s.created_by, 'nights', s.check_out - s.check_in, 'net_rate', s.net_rate,
        'discount_percent', s.discount_percent, 'total', (s.check_out - s.check_in) * coalesce(s.net_rate, 0),
        'paid', coalesce((select sum(p.amount) from booking_payments p where p.booking_id = s.id), 0)) order by s.check_in desc)
      from (select * from bookings x where x.guest_id = g.id and x.hotel_id = p_hotel order by x.check_in desc, x.created_at desc limit 30) s), '[]'::jsonb))
  into v
  from bookings b where b.guest_id = g.id and b.hotel_id = p_hotel;
  return v;
end $$;

create or replace function staff_save_guest(p_hotel uuid, p_guest uuid, p_name text, p_phone text, p_notes text default null,
                                            p_usual_discount numeric default 0) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_name   text := left(trim(coalesce(p_name, '')), 80);
  v_phone  text := norm_phone(p_phone);
  v_digits text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  if v_name = '' then return jsonb_build_object('ok', false, 'reason', 'name'); end if;
  if coalesce(p_usual_discount, 0) < 0 or coalesce(p_usual_discount, 0) > 100 then return jsonb_build_object('ok', false, 'reason', 'discount'); end if;
  if not exists (select 1 from guests where id = p_guest and hotel_id = p_hotel) then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if length(v_digits) >= 7 and exists (select 1 from guests where hotel_id = p_hotel and id <> p_guest and phone like '%' || v_digits) then
    return jsonb_build_object('ok', false, 'reason', 'phone_taken');
  end if;
  update guests set name = v_name, phone = v_phone, notes = nullif(left(trim(coalesce(p_notes, '')), 600), ''),
                    usual_discount = coalesce(p_usual_discount, 0), updated_at = now(), updated_by = nullif(jwt_email(), '')
  where id = p_guest and hotel_id = p_hotel;
  return jsonb_build_object('ok', true);
end $$;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('staff_find_guests', 'staff_guest_profile', 'staff_save_guest') loop
    execute format('revoke execute on function %s from public, anon', r.sig);
    execute format('grant execute on function %s to authenticated, service_role', r.sig);
  end loop;
end $$;
