-- Test for sql/072_room_numbers.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/072_room_numbers.sql execution/test_room_numbers.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); desk text := 'desk-rooms@test.invalid'; t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; n int;
begin
  -- the hotel's own list: 41 numbers, none twice, and as many per type as the type has rooms
  select count(*) into n from room_types rt join hotels ht on ht.id = rt.hotel_id, unnest(rt.room_numbers) x where ht.slug = 'deerocket';
  assert n = 41, 'all numbers: ' || n;
  assert (select count(distinct x) from room_types rt join hotels ht on ht.id = rt.hotel_id, unnest(rt.room_numbers) x where ht.slug = 'deerocket') = 41, 'none twice';
  assert not exists (select 1 from room_types rt join hotels ht on ht.id = rt.hotel_id
                      where ht.slug = 'deerocket' and rt.active and cardinality(rt.room_numbers) <> rt.total_rooms), 'as many numbers as rooms';

  insert into hotels (id, slug, name) values (h, 'rooms-a-test', 'Rooms A');
  insert into staff_users (email, name, role, hotel_id) values (desk, 'Tolani', 'staff', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate, room_numbers) values (h, 'Studio', 3, 20000, array['1', '2', '3']), (h, 'Suite', 1, 50000, '{}');
  perform set_config('request.jwt.claims', json_build_object('email', desk, 'role', 'authenticated')::text, true);

  r := staff_create_group(h, 'Ada Obi', '08031111111', t, t + 2,
         '[{"type":"Studio","qty":2,"numbers":["2","3"]},{"type":"Suite","qty":1}]', 'walk-in', false, 0);
  assert r->>'ok' = 'true' and (r->>'rooms')::int = 3, 'booked: ' || r::text;
  assert (select array_agg(room_number order by room_number) from bookings where hotel_id = h and room_type = 'Studio') = array['2', '3'], 'each room got its number';
  assert (select room_number is null from bookings where hotel_id = h and room_type = 'Suite'), 'no number where none was chosen';

  -- a number already held refuses the whole booking
  r := staff_create_group(h, 'Bola Ade', '08032222222', t, t + 1, '[{"type":"Studio","qty":1,"numbers":["2"]}]', 'walk-in', false, 0);
  assert r->>'reason' = 'room_taken', 'taken: ' || r::text;
  assert (select count(*) from bookings where hotel_id = h) = 3, 'nothing half booked';

  -- without numbers it works as before
  r := staff_create_group(h, 'Chi Eze', '08033333333', t + 5, t + 6, '[{"type":"Studio","qty":2}]', 'phone', false, 0);
  assert r->>'ok' = 'true', 'no numbers: ' || r::text;
  raise exception 'ALL OK';
end $$;
