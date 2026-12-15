-- Test for sql/059_change_checkout_all.sql (needs 058). Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/058_change_checkout.sql+sql/059_change_checkout_all.sql ...  (see below)
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); em text := 'desk-coa@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; ids uuid[]; w uuid[]; x uuid; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'coa-a', 'COA A'), (h2, 'coa-b', 'COA B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'manager', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 6, 20000), (h, 'Suite', 2, 50000), (h2, 'Studio', 2, 1);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  -- five rooms booked together, in house since two days ago, to leave in 6 days: move all to leave in 3
  r := staff_create_group(h, 'Big Company', '08030000001', t - 2, t + 6, '[{"type":"Studio","qty":5}]', 'walk-in', true);
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  assert array_length(ids, 1) = 5 and (select count(*) from bookings where id = any(ids) and status = 'checked_in') = 5, 'five in house: ' || r::text;
  r := staff_set_checkout_all(ids[3], t + 3);
  assert r->>'ok' = 'true' and (r->>'rooms')::int = 5 and (r->>'nights_changed')::int = -15, 'all five moved: ' || r::text;
  assert (select count(*) from bookings where id = any(ids) and check_out = t + 3) = 5, 'every room now leaves on the new day';
  assert (select count(*) from activity_log where hotel_id = h and action = 'dates_changed') = 5, 'each room is logged';

  -- longer again: fine while rooms are free
  r := staff_set_checkout_all(ids[1], t + 5);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = 10, 'longer: ' || r::text;

  -- a room that is already out is left alone; the others still move
  perform staff_set_status(ids[5], 'checkout');
  r := staff_set_checkout_all(ids[1], t + 4);
  assert r->>'ok' = 'true' and (r->>'rooms')::int = 4, 'four rooms still in the stay: ' || r::text;
  assert (select check_out from bookings where id = ids[5]) <> t + 4, 'the one checked out is untouched';
  assert staff_set_checkout_all(ids[5], t + 6)->>'reason' = 'done', 'starting from a finished room is refused';

  -- all or nothing: one room cannot go before its own check-in, so none move
  r := staff_create_group(h, 'Mixed Dates', '08030000002', t, t + 5, ('[{"type":"Suite","qty":1},{"type":"Studio","qty":1,"check_in":"' || (t + 3)::text || '"}]')::jsonb, 'walk-in');
  w := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  r := staff_set_checkout_all(w[1], t + 2);
  assert r->>'ok' = 'false' and r->>'reason' = 'dates', 'one room arrives after that day: ' || r::text;
  assert not exists (select 1 from bookings where id = any(w) and check_out = t + 2), 'no room was moved';

  -- sold out on the added nights stops the whole booking and names the room type
  r := staff_create_group(h, 'Suites', '08030000003', t + 10, t + 11, '[{"type":"Suite","qty":2}]', 'walk-in');
  w := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  r := staff_create_booking(h, 'Holder', '08030000004', 'Suite', t + 11, t + 13, 'phone', null, false);
  assert r->>'ok' = 'true', 'holder booked: ' || r::text;
  r := staff_set_checkout_all(w[1], t + 12);
  assert r->>'ok' = 'false' and r->>'reason' = 'sold_out' and r->>'room_type' = 'Suite', 'sold out: ' || r::text;
  assert (select count(*) from bookings where id = any(w) and check_out = t + 11) = 2, 'neither suite moved';

  -- one room on its own is a booking of one
  r := staff_create_booking(h, 'Solo', '08030000005', 'Studio', t + 20, t + 22, 'phone', null, false);
  x := (r->>'booking_id')::uuid;
  assert (staff_set_checkout_all(x, t + 21)->>'rooms')::int = 1, 'a single room works';

  -- a stranger is refused; another hotel's booking is not found
  perform set_config('request.jwt.claims', json_build_object('email', 'nobody@test.invalid', 'role', 'authenticated')::text, true);
  begin perform staff_set_checkout_all(x, t + 22); denied := false; exception when others then denied := true; end;
  assert denied, 'a stranger is refused';
  insert into staff_users (email, name, role, hotel_id) values ('desk-coa2@test.invalid', 'Other', 'manager', h2);
  perform set_config('request.jwt.claims', json_build_object('email', 'desk-coa2@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_checkout_all(x, t + 22)->>'reason' = 'not_found', 'another hotel''s booking is not found';

  raise exception 'ALL OK';
end $$;
