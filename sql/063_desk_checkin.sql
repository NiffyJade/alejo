-- Desk check-in form for busy times (run after 062; safe to re-run).
--
-- A walk-in guest scans the hotel's QR code (or uses a tablet at the desk) and fills in their own details on website/desk.html.
-- The entry waits in `desk_requests` and shows at the top of the dashboard's Bookings page. Staff take the money and check the guest in,
-- which makes the ordinary booking (staff_create_booking / staff_create_group). NOTHING is booked and no room is held until then, so a
-- form sent by mistake or for fun costs nothing.
-- The form is off until a manager switches it on for the hotel (hotel setting DESK_FORM).

create table if not exists desk_requests (
  id          uuid primary key default gen_random_uuid(),
  hotel_id    uuid not null references hotels(id) on delete cascade,
  token       text not null,                    -- one filled form: sending it again changes the same line, never adds one
  day         date not null,                    -- the hotel's day
  day_no      int  not null,                    -- "you are number 7", counted per day
  name        text not null,
  phone       text not null,
  rooms       jsonb not null,                   -- [{"type": name, "qty": n}]
  nights      int  not null check (nights between 1 and 30),
  pay_with    text,
  note        text,
  status      text not null default 'waiting' check (status in ('waiting', 'done', 'removed')),
  created_at  timestamptz not null default now(),
  handled_at  timestamptz,
  handled_by  text,
  booking_id  uuid,
  unique (hotel_id, token)
);
create index if not exists desk_requests_waiting on desk_requests (hotel_id, created_at) where status = 'waiting';
alter table desk_requests enable row level security;
revoke all on desk_requests from anon, authenticated;
grant all on desk_requests to service_role;

create or replace function desk_hotel(p_slug text) returns uuid
language sql stable security definer set search_path = public as $$
  select h.id from hotels h
   where h.active and h.slug = lower(trim(coalesce(p_slug, '')))
     and exists (select 1 from hotel_settings s where s.hotel_id = h.id and s.key = 'DESK_FORM' and s.value = 'on')
$$;

-- what the public form shows: room types, the price a night and whether they are free for this many nights from today
create or replace function desk_form(p_slug text, p_nights int default 1) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  h uuid := desk_hotel(p_slug);
  n int := least(greatest(coalesce(p_nights, 1), 1), 30);
  t date;
begin
  if h is null then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  t := (now() at time zone hotel_tz(h))::date;
  return jsonb_build_object('ok', true, 'hotel', (select name from hotels where id = h), 'today', t, 'nights', n,
    'rooms', coalesce((select jsonb_agg(jsonb_build_object('type', rt.name, 'rate', rt.nightly_rate,
                                'free', least(greatest(rooms_free(h, rt.name, t, t + n), 0), 10))     -- the public is never told more than 10
                                order by rt.nightly_rate nulls last, rt.name)
                         from room_types rt where rt.hotel_id = h and rt.active and rt.total_rooms > 0), '[]'::jsonb));
end $$;

create or replace function desk_submit(p_slug text, p_token text, p_name text, p_phone text, p_rooms jsonb, p_nights int,
                                       p_pay text default null, p_note text default null) returns jsonb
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
  if p_nights is null or p_nights not between 1 and 30 then return jsonb_build_object('ok', false, 'reason', 'nights'); end if;
  if jsonb_typeof(p_rooms) is distinct from 'array' or jsonb_array_length(p_rooms) not between 1 and 20 then
    return jsonb_build_object('ok', false, 'reason', 'rooms');
  end if;
  v_today := (now() at time zone hotel_tz(h))::date;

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
    if rooms_free(h, v_type, v_today, v_today + p_nights) < (v_want ->> v_type)::int then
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
      update desk_requests set name = v_name, phone = v_phone, rooms = v_rooms, nights = p_nights, pay_with = v_pay, note = v_note
       where id = v_old.id;
    end if;
    return jsonb_build_object('ok', true, 'no', v_old.day_no, 'handled', v_old.status <> 'waiting');
  end if;
  if (select count(*) from desk_requests where hotel_id = h and status = 'waiting' and created_at > now() - interval '18 hours') >= 100 then
    return jsonb_build_object('ok', false, 'reason', 'busy');
  end if;

  delete from desk_requests where hotel_id = h and created_at < now() - interval '30 days';      -- the booking keeps what matters
  select coalesce(max(day_no), 0) + 1 into v_no from desk_requests where hotel_id = h and day = v_today;
  insert into desk_requests (hotel_id, token, day, day_no, name, phone, rooms, nights, pay_with, note)
  values (h, p_token, v_today, v_no, v_name, v_phone, v_rooms, p_nights, v_pay, v_note);

  begin                                          -- a push to staff phones; its failure never loses the guest's form
    if push_wanted(h) then
      insert into push_events (hotel_id, kind, title, body, url)
      values (h, 'request', 'Guest waiting at the desk',
              'Number ' || v_no || ' · ' || push_words(v_name) || ' · ' || v_total || case when v_total = 1 then ' room' else ' rooms' end
                || ', ' || p_nights || case when p_nights = 1 then ' night' else ' nights' end,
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
    'waiting', coalesce((select jsonb_agg(jsonb_build_object(
        'id', d.id, 'no', d.day_no, 'name', d.name, 'phone', d.phone, 'nights', d.nights, 'pay_with', d.pay_with, 'note', d.note,
        'minutes', greatest(floor(extract(epoch from now() - d.created_at) / 60), 0)::int,
        -- a booking goes under the name already on file for this phone number; staff are told before they press the button
        'known', (select g.name from guests g where g.hotel_id = p_hotel and length(regexp_replace(d.phone, '\D', '', 'g')) >= 7
                    and g.phone like '%' || right(regexp_replace(d.phone, '\D', '', 'g'), 10) order by g.created_at limit 1),
        'rooms', (select jsonb_agg(jsonb_build_object('type', x ->> 'type', 'qty', (x ->> 'qty')::int,
                    'rate', (select nightly_rate from room_types where hotel_id = p_hotel and name = x ->> 'type'),
                    'free', greatest(rooms_free(p_hotel, x ->> 'type', t, t + d.nights), 0))) from jsonb_array_elements(d.rooms) x)
      ) order by d.created_at, d.day_no)
      from desk_requests d where d.hotel_id = p_hotel and d.status = 'waiting' and d.created_at > now() - interval '18 hours'), '[]'::jsonb));
end $$;

create or replace function staff_desk_switch(p_hotel uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not is_hotel_staff(p_hotel) or not coalesce(has_role(p_hotel, 'manager'), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  insert into hotel_settings (hotel_id, key, value) values (p_hotel, 'DESK_FORM', case when p_on then 'on' else 'off' end)
  on conflict (hotel_id, key) do update set value = excluded.value, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- take the money and check them in: the waiting line becomes ordinary bookings, once
create or replace function staff_desk_check_in(p_id uuid, p_rooms jsonb, p_nights int, p_paid numeric default 0, p_method text default null,
                                               p_room_number text default null, p_check_in_now boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d   desk_requests%rowtype;
  t   date;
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

  if qty = 1 then
    r := staff_create_booking(d.hotel_id, d.name, d.phone, p_rooms -> 0 ->> 'type', t, t + p_nights, 'walk-in', p_room_number,
                              coalesce(p_check_in_now, false), coalesce(p_paid, 0), p_method);
  else
    r := staff_create_group(d.hotel_id, d.name, d.phone, t, t + p_nights, p_rooms, 'walk-in', coalesce(p_check_in_now, false),
                            coalesce(p_paid, 0), p_method);
  end if;
  if coalesce((r ->> 'ok')::boolean, false) then
    update desk_requests set status = 'done', handled_at = now(), handled_by = jwt_email(), booking_id = (r ->> 'booking_id')::uuid
     where id = d.id;
  end if;
  return r;
end $$;

create or replace function staff_desk_remove(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d desk_requests%rowtype;
begin
  select * into d from desk_requests where id = p_id for update;
  if not found or not is_hotel_staff(d.hotel_id) then raise exception 'not allowed' using errcode = '42501'; end if;
  if d.status <> 'waiting' then return jsonb_build_object('ok', false, 'reason', 'desk_gone'); end if;
  update desk_requests set status = 'removed', handled_at = now(), handled_by = jwt_email() where id = d.id;
  return jsonb_build_object('ok', true);
end $$;

-- only these two are open to the public; the form being off (the default) refuses everything
revoke all on function desk_hotel(text) from public, anon, authenticated;
revoke all on function desk_form(text, int) from public;
revoke all on function desk_submit(text, text, text, text, jsonb, int, text, text) from public;
grant execute on function desk_form(text, int) to anon, authenticated, service_role;
grant execute on function desk_submit(text, text, text, text, jsonb, int, text, text) to anon, authenticated, service_role;
revoke all on function staff_desk_list(uuid) from public, anon;
revoke all on function staff_desk_switch(uuid, boolean) from public, anon;
revoke all on function staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean) from public, anon;
revoke all on function staff_desk_remove(uuid) from public, anon;
grant execute on function staff_desk_list(uuid) to authenticated, service_role;
grant execute on function staff_desk_switch(uuid, boolean) to authenticated, service_role;
grant execute on function staff_desk_check_in(uuid, jsonb, int, numeric, text, text, boolean) to authenticated, service_role;
grant execute on function staff_desk_remove(uuid) to authenticated, service_role;
