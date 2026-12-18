-- Test for sql/069_rooms_free_by_night.sql. Dry run: python -I -X utf8 execution/dry_run_sql.py sql/069_rooms_free_by_night.sql execution/test_rooms_by_night.sql
do $$
declare
  h uuid := gen_random_uuid(); t date := (now() at time zone 'Africa/Lagos')::date; g uuid := gen_random_uuid(); r record; n int;
begin
  insert into hotels (id, slug, name) values (h, 'rbn-test', 'RBN');
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 3, 20000), (h, 'Suite', 2, 50000);
  insert into guests (id, hotel_id, name, phone) values (g, h, 'Ada', '08030000000');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, source) values
    (h, g, 'Studio', t + 2, t + 5, 'booked', 'walk-in'),
    (h, g, 'Studio', t + 3, t + 4, 'checked_in', 'walk-in'),
    (h, g, 'Studio', t + 2, t + 9, 'cancelled', 'walk-in'),
    (h, g, 'Suite',  t - 1, t + 1, 'checked_in', 'walk-in');
  insert into room_blocks (hotel_id, room_type, start_date, end_date, rooms) values (h, 'Suite', t + 4, t + 6, 1);
  select count(*) into n from rooms_free_by_night(h, t, 10);
  assert n = 20, 'two types over ten nights: ' || n;
  -- it agrees with rooms_free() on every night and type
  for r in select * from rooms_free_by_night(h, t, 10) loop
    assert r.free = rooms_free(h, r.room_type, r.day, r.day + 1), 'same as rooms_free: ' || r::text;
  end loop;
  assert (select free from rooms_free_by_night(h, t, 10) where day = t + 3 and room_type = 'Studio') = 1, 'two studios taken on day 3';
  assert (select free from rooms_free_by_night(h, t, 10) where day = t + 2 and room_type = 'Studio') = 2, 'a cancelled stay counts for nothing';
  assert (select free from rooms_free_by_night(h, t, 10) where day = t + 5 and room_type = 'Suite') = 1, 'a blocked suite';
  assert (select free from rooms_free_by_night(h, t, 10) where day = t and room_type = 'Suite') = 1, 'in house tonight';
  assert (select count(*) from rooms_free_by_night(h, t, 500)) = 240, 'at most 120 nights';
  assert not has_function_privilege('anon', 'rooms_free_by_night(uuid,date,integer)', 'execute'), 'anon cannot call it';
  assert not has_function_privilege('authenticated', 'rooms_free_by_night(uuid,date,integer)', 'execute'), 'nor a signed-in browser';
  raise exception 'ALL OK';
end $$;
