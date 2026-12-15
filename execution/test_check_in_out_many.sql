-- Test for sql/057_check_in_out_many.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/057_check_in_out_many.sql execution/test_check_in_out_many.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); em text := 'desk-many@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; ids uuid[]; one uuid; n int; denied boolean; v jsonb;
begin
  insert into hotels (id, slug, name) values (h, 'many-a', 'Many A'), (h2, 'many-b', 'Many B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'staff', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 12, 20000), (h2, 'Studio', 5, 1);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  -- a booking of five rooms, arriving today
  r := staff_create_group(h, 'Big Company', '08030000001', t, t + 2, '[{"type":"Studio","qty":5}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  assert array_length(ids, 1) = 5, 'five rooms';

  -- check them all in with one call
  v := staff_set_status_many(ids, 'checkin');
  assert v->>'ok' = 'true' and (v->>'done')::int = 5 and jsonb_array_length(v->'failed') = 0, 'all five checked in: ' || v::text;
  assert (select count(*) from bookings where id = any(ids) and status = 'checked_in') = 5, 'stored as checked in';

  -- one is checked out on its own; then "check out all" does the other four and reports the one it could not do
  perform staff_set_status(ids[1], 'checkout');
  v := staff_set_status_many(ids, 'checkout');
  assert (v->>'done')::int = 4 and jsonb_array_length(v->'failed') = 1 and v->'failed'->0->>'id' = ids[1]::text and v->'failed'->0->>'reason' = 'not_in_house',
         'four done, the one already out is reported: ' || v::text;
  assert (select count(*) from bookings where id = any(ids) and status = 'checked_out') = 5, 'all five are out';

  -- leaving early shortens each stay (the same rule as one room): the nights are counted for all the rooms
  r := staff_create_group(h, 'Early Leavers', '08030000002', t, t + 3, '[{"type":"Studio","qty":3}]', 'walk-in', true);
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  v := staff_set_status_many(ids, 'checkout');
  assert (v->>'done')::int = 3 and (v->>'nights_removed')::int = 3 * 2, 'three rooms leave two nights early each: ' || v::text;

  -- early arrival needs a room tonight for each; the ones that cannot be moved do not stop the others
  r := staff_create_group(h, 'Early Birds', '08030000003', t + 1, t + 2, '[{"type":"Studio","qty":2}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  v := staff_set_status_many(ids, 'checkin');
  assert (v->>'done')::int = 2 and (v->>'nights_added')::int = 2, 'two early arrivals start today: ' || v::text;

  -- a stranger's room ids are refused one by one, and nothing is changed
  insert into guests (id, hotel_id, name) values (gen_random_uuid(), h2, 'Other') returning id into one;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h2, one, 'Studio', t, t + 1, 'walk-in') returning id into one;
  v := staff_set_status_many(array[one], 'checkin');
  assert (v->>'done')::int = 0 and v->'failed'->0->>'reason' = 'not_found', 'another hotel''s room is not found: ' || v::text;
  assert (select status from bookings where id = one) = 'booked', 'and it is untouched';

  -- bad input
  assert staff_set_status_many(array[]::uuid[], 'checkin')->>'reason' = 'too_many', 'nothing to do';
  assert staff_set_status_many(array(select gen_random_uuid() from generate_series(1, 61)), 'checkin')->>'reason' = 'too_many', 'at most 60 rooms';
  assert staff_set_status_many(ids, 'delete')->>'reason' = 'action', 'only check in and check out';
  assert (staff_set_status_many(array[ids[1], ids[1]], 'checkout')->>'done')::int = 1, 'the same room twice is done once';

  -- the staff group gets ONE message for the five rooms of a group, and for the rooms of one website booking
  r := staff_create_group(h, 'Message Guest', '08030000004', t, t + 1, '[{"type":"Studio","qty":3}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  update bookings set group_id = null, web_ref = 'WEB-123' where id = any(ids);
  perform staff_set_status_many(ids, 'checkin');
  v := claim_staff_alerts(500);
  assert (select count(distinct e->'booking'->>'group_id') from jsonb_array_elements(v) e where e->>'kind' = 'checked_in' and e->'booking'->>'guest' = 'Message Guest') = 1,
         'the three rooms of a website booking share one key, so one message';

  -- access
  reset role; set local role anon;
  denied := false; begin perform staff_set_status_many(ids, 'checkout'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'visitors cannot';
  reset role; set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'stranger@test.invalid', 'role', 'authenticated')::text, true);
  denied := false; begin perform staff_set_status_many(ids, 'checkout'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'someone who works at no hotel cannot';
  reset role;

  raise exception 'ALL OK';
end $$;
