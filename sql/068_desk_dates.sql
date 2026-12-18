-- The desk form takes a check-in day and a check-out day (run after 067; safe to re-run).
--
-- Until now a guest on the desk form (website/desk.html, sql/063) chose a number of nights from today. They now pick the day they arrive
-- (today, or up to 60 days ahead) and the day they leave, up to 30 nights. The staff card shows both days and the booking is made for them.
-- Nothing is held until staff take the payment, as before. A request for a later day stays on the list until that day has passed.
-- The old calls (no dates) still work and mean "from today", so the page keeps working while the new one is being published.

alter table desk_requests add column if not exists check_in  date;
alter table desk_requests add column if not exists check_out date;

drop function if exists desk_form(text, int);
drop function if exists desk_submit(text, text, text, text, jsonb, int, text, text);
drop function if exists staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean);

-- what the public form shows: the dates (kept inside what is allowed), room types, prices and whether they are free on those dates
create or replace function desk_form(p_slug text, p_nights int default 1, p_check_in date default null, p_check_out date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  h  uuid := desk_hotel(p_slug);
  t  date;
  ci date;
  co date;
begin
  if h is null then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  t  := (now() at time zone hotel_tz(h))::date;
  ci := least(greatest(coalesce(p_check_in, t), t), t + 60);
  co := coalesce(p_check_out, ci + least(greatest(coalesce(p_nights, 1), 1), 30));
  if co <= ci then co := ci + 1; end if;
  if co > ci + 30 then co := ci + 30; end if;
  return jsonb_build_object('ok', true, 'hotel', (select name from hotels where id = h), 'today', t, 'last_day', t + 60,
    'check_in', ci, 'check_out', co, 'nights', co - ci,
    'rooms', coalesce((select jsonb_agg(jsonb_build_object('type', rt.name, 'rate', rt.nightly_rate,
                                'free', least(greatest(rooms_free(h, rt.name, ci, co), 0), 10))     -- the public is never told more than 10
                                order by rt.nightly_rate nulls last, rt.name)
                         from room_types rt where rt.hotel_id = h and rt.active and rt.total_rooms > 0), '[]'::jsonb));
end $$;

create or replace function desk_submit(p_slug text, p_token text, p_name text, p_phone text, p_rooms jsonb, p_nights int,
                                       p_pay text default null, p_note text default null, p_check_in date default null, p_check_out date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  h       uuid := desk_hotel(p_slug);
  v_name  text := left(trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 80);
  v_phone text := left(trim(coalesce(p_phone, '')), 30);
  v_digits text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  v_pay   text := case when p_pay in ('cash', 'transfer', 'pos') then p_pay end;
  v_note  text := nullif(left(trim(coalesce(p_note, '')), 200), '');
  v_who   text;
  v_today date;
  v_in    date;
  v_out   date;
  v_n     int;
  v_line  jsonb;
  v_type  text;
  v_want  jsonb := '{}';                        -- room type -> how many
  v_rooms jsonb;
  v_total int := 0;
  v_old   desk_requests%rowtype;
  v_no    int;
begin
  if h is null then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  if length(coalesce(p_token, '')) not between 8 and 64 then return jsonb_build_object('ok', false, 'reason', 'token'); end if;
  if length(v_name) < 2 then return jsonb_build_object('ok', false, 'reason', 'name'); end if;
  if length(v_digits) not between 7 and 15 then return jsonb_build_object('ok', false, 'reason', 'phone'); end if;
  v_today := (now() at time zone hotel_tz(h))::date;
  v_in := coalesce(p_check_in, v_today);
  if v_in < v_today or v_in > v_today + 60 then return jsonb_build_object('ok', false, 'reason', 'dates'); end if;
  if p_check_out is null and (p_nights is null or p_nights not between 1 and 30) then return jsonb_build_object('ok', false, 'reason', 'nights'); end if;
  v_out := coalesce(p_check_out, v_in + p_nights);
  v_n := v_out - v_in;
  if v_n not between 1 and 30 then return jsonb_build_object('ok', false, 'reason', 'nights'); end if;
  if jsonb_typeof(p_rooms) is distinct from 'array' or jsonb_array_length(p_rooms) not between 1 and 20 then
    return jsonb_build_object('ok', false, 'reason', 'rooms');
  end if;

  for v_line in select value from jsonb_array_elements(p_rooms) loop
    if coalesce(v_line ->> 'qty', '') !~ '^[0-9]{1,2}$' then return jsonb_build_object('ok', false, 'reason', 'rooms'); end if;
    if (v_line ->> 'qty')::int = 0 then continue; end if;
    select name into v_type from room_types where hotel_id = h and active and lower(name) = lower(coalesce(v_line ->> 'type', ''));
    if v_type is null then return jsonb_build_object('ok', false, 'reason', 'rooms'); end if;
    v_want := jsonb_set(v_want, array[v_type], to_jsonb(coalesce((v_want ->> v_type)::int, 0) + (v_line ->> 'qty')::int));
    v_total := v_total + (v_line ->> 'qty')::int;
  end loop;
  if v_total not between 1 and 10 then return jsonb_build_object('ok', false, 'reason', 'rooms'); end if;
  for v_type in select k from jsonb_object_keys(v_want) k loop
    if rooms_free(h, v_type, v_in, v_out) < (v_want ->> v_type)::int then
      return jsonb_build_object('ok', false, 'reason', 'sold_out', 'room_type', v_type);
    end if;
  end loop;
  select jsonb_agg(jsonb_build_object('type', key, 'qty', value::int) order by key) into v_rooms from jsonb_each_text(v_want);

  -- many guests may share the hotel's Wi-Fi, so the limit for one address is generous; the address is stored only as a hash
  v_who := md5(coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'cf-connecting-ip',
                        split_part(coalesce(nullif(current_setting('request.headers', true), '')::json ->> 'x-forwarded-for', ''), ',', 1)));
  if not web_allow(h, 'desk', v_who, 60, 150, 10) then return jsonb_build_object('ok', false, 'reason', 'busy'); end if;

  perform pg_advisory_xact_lock(hashtext('desk:' || h::text));
  select * into v_old from desk_requests where hotel_id = h and token = p_token;
  if found then
    if v_old.status = 'waiting' then
      update desk_requests set name = v_name, phone = v_phone, rooms = v_rooms, nights = v_n, check_in = v_in, check_out = v_out, pay_with = v_pay, note = v_note
       where id = v_old.id;
    end if;
    return jsonb_build_object('ok', true, 'no', v_old.day_no, 'handled', v_old.status <> 'waiting');
  end if;
  if (select count(*) from desk_requests where hotel_id = h and status = 'waiting' and created_at > now() - interval '18 hours') >= 100 then
    return jsonb_build_object('ok', false, 'reason', 'busy');
  end if;

  delete from desk_requests where hotel_id = h and created_at < now() - interval '30 days';      -- the booking keeps what matters
  select coalesce(max(day_no), 0) + 1 into v_no from desk_requests where hotel_id = h and day = v_today;
  insert into desk_requests (hotel_id, token, day, day_no, name, phone, rooms, nights, check_in, check_out, pay_with, note)
  values (h, p_token, v_today, v_no, v_name, v_phone, v_rooms, v_n, v_in, v_out, v_pay, v_note);

  begin                                          -- a push to staff phones; its failure never loses the guest's form
    if push_wanted(h) then
      insert into push_events (hotel_id, kind, title, body, url)
      values (h, 'request', 'Guest waiting at the desk',
              'Number ' || v_no || ' · ' || push_words(v_name) || ' · ' || v_total || case when v_total = 1 then ' room' else ' rooms' end
                || ', ' || v_n || case when v_n = 1 then ' night' else ' nights' end
                || case when v_in > v_today then ', arriving ' || to_char(v_in, 'FMDy FMDD FMMon') else '' end,
              '/app/bookings.html');
    end if;
  exception when others then null;
  end;
  return jsonb_build_object('ok', true, 'no', v_no, 'handled', false);
end $$;

-- ---------------------------------------------------------------- the dashboard
create or replace function staff_desk_list(p_hotel uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t date;
begin
  if not is_hotel_staff(p_hotel) then raise exception 'not allowed' using errcode = '42501'; end if;
  t := (now() at time zone hotel_tz(p_hotel))::date;
  return jsonb_build_object('ok', true,
    'on', exists (select 1 from hotel_settings where hotel_id = p_hotel and key = 'DESK_FORM' and value = 'on'),
    'slug', (select slug from hotels where id = p_hotel),
    'can_switch', coalesce(has_role(p_hotel, 'manager'), false),
    'today', t,
    'waiting', coalesce((select jsonb_agg(jsonb_build_object(
        'id', d.id, 'no', d.day_no, 'name', d.name, 'phone', d.phone, 'nights', d.nights, 'pay_with', d.pay_with, 'note', d.note,
        'check_in', coalesce(d.check_in, d.day), 'check_out', coalesce(d.check_out, d.day + d.nights),
        'minutes', greatest(floor(extract(epoch from now() - d.created_at) / 60), 0)::int,
        -- a booking goes under the name already on file for this phone number; staff are told before they press the button
        'known', (select g.name from guests g where g.hotel_id = p_hotel and length(regexp_replace(d.phone, '\D', '', 'g')) >= 7
                    and g.phone like '%' || right(regexp_replace(d.phone, '\D', '', 'g'), 10) order by g.created_at limit 1),
        'rooms', (select jsonb_agg(jsonb_build_object('type', x ->> 'type', 'qty', (x ->> 'qty')::int,
                    'rate', (select nightly_rate from room_types where hotel_id = p_hotel and name = x ->> 'type'),
                    'free', greatest(rooms_free(p_hotel, x ->> 'type', greatest(coalesce(d.check_in, d.day), t), greatest(coalesce(d.check_out, d.day + d.nights), t + 1)), 0)))
                  from jsonb_array_elements(d.rooms) x)
      ) order by d.created_at, d.day_no)
      from desk_requests d where d.hotel_id = p_hotel and d.status = 'waiting'
       and (d.created_at > now() - interval '18 hours' or coalesce(d.check_in, d.day) >= t)), '[]'::jsonb));
end $$;

-- take the money and check in: the waiting line becomes ordinary bookings, once. p_check_in is the day they arrive (blank: today).
create or replace function staff_desk_check_in(p_id uuid, p_rooms jsonb, p_nights int, p_paid numeric default 0, p_method text default null,
                                               p_room_number text default null, p_check_in_now boolean default true, p_check_in date default null) returns jsonb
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
                              now_in, coalesce(p_paid, 0), p_method);
  else
    r := staff_create_group(d.hotel_id, d.name, d.phone, ci, ci + p_nights, p_rooms, 'walk-in', now_in,
                            coalesce(p_paid, 0), p_method);
  end if;
  if coalesce((r ->> 'ok')::boolean, false) then
    update desk_requests set status = 'done', handled_at = now(), handled_by = jwt_email(), booking_id = (r ->> 'booking_id')::uuid
     where id = d.id;
  end if;
  return r;
end $$;

revoke all on function desk_form(text, int, date, date) from public;
revoke all on function desk_submit(text, text, text, text, jsonb, int, text, text, date, date) from public;
grant execute on function desk_form(text, int, date, date) to anon, authenticated, service_role;
grant execute on function desk_submit(text, text, text, text, jsonb, int, text, text, date, date) to anon, authenticated, service_role;
revoke all on function staff_desk_list(uuid) from public, anon;
revoke all on function staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean, date) from public, anon;
grant execute on function staff_desk_list(uuid) to authenticated, service_role;
grant execute on function staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean, date) to authenticated, service_role;
