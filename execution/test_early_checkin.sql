-- Test for sql/034_early_checkin.sql. Before 034 is applied, as a DRY RUN:
--   python -I -X utf8 execution/dry_run_sql.py sql/034_early_checkin.sql execution/test_early_checkin.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; g uuid; b_early uuid; b_full uuid; b_today uuid; b_late uuid; b_other uuid; r jsonb; n int;
begin
  insert into hotels (id, slug, name) values (h, 'early-test', 'Early Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 3, 30000), (h, 'Suite', 1, 90000);
  insert into staff_users (hotel_id, email, name, role) values (h, 'early.staff@test.invalid', 'S', 'staff');
  insert into guests (hotel_id, name) values (h, 'G') returning id into g;
  -- booked from tomorrow, sold at 30,000; the room price then goes up (the early night must use the booked price)
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out) values (h, g, 'Studio', t + 1, t + 4) returning id into b_early;
  update room_types set nightly_rate = 35000 where hotel_id = h and name = 'Studio';
  -- the only Suite: one stay from tomorrow, and another guest already in it tonight
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out) values (h, g, 'Suite', t + 1, t + 3) returning id into b_full;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, g, 'Suite', t - 1, t + 1, 'checked_in') returning id into b_other;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out) values (h, g, 'Studio', t, t + 1) returning id into b_today;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out) values (h, g, 'Studio', t - 1, t + 2) returning id into b_late;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'early.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- a day early, with a Studio free tonight: the stay now starts today, one night added, at the booked price
  r := staff_set_status(b_today, 'checkin');                          -- the guest due today first: takes one Studio tonight
  assert (r->>'ok')::boolean and (r->>'nights_added')::int = 0, 'on time: no change to the dates';
  r := staff_set_status(b_early, 'checkin');
  assert (r->>'ok')::boolean and (r->>'nights_added')::int = 1 and (r->>'check_in')::date = t, 'early: starts today, one night added: ' || r::text;
  reset role;
  assert (select check_in = t and status = 'checked_in' and nightly_rate = 30000 from bookings where id = b_early), 'dates moved, booked price kept';
  assert rooms_free(h, 'Studio', t, t + 1) = 0, 'tonight all 3 Studios count as taken (due today, the late arrival, the early one)';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'early.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- a day early, but the only Suite is taken tonight: refused, nothing changes
  r := staff_set_status(b_full, 'checkin');
  assert r->>'reason' = 'early_no_room' and r->>'room_type' = 'Suite', 'no room tonight: refused: ' || r::text;
  reset role;
  assert (select check_in = t + 1 and status = 'booked' from bookings where id = b_full), 'the refused stay is untouched';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'early.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- arriving a day late keeps the booked dates
  r := staff_set_status(b_late, 'checkin');
  reset role;
  assert (r->>'ok')::boolean and (select check_in from bookings where id = b_late) = t - 1, 'late arrival keeps its dates';

  -- the repair: a stay checked in early before this file (dates never moved) now starts on its check-in day
  update bookings set status = 'booked', checked_in_at = null where id = b_full;
  update bookings set status = 'checked_out' where id = b_other;
  update bookings set status = 'checked_in', checked_in_at = now() where id = b_full;    -- as the old function did
  update bookings b set check_in = (b.checked_in_at at time zone hotel_tz(b.hotel_id))::date
  where b.status = 'checked_in' and b.checked_in_at is not null and (b.checked_in_at at time zone hotel_tz(b.hotel_id))::date < b.check_in and b.hotel_id = h;
  get diagnostics n = row_count;
  assert n = 1 and (select check_in from bookings where id = b_full) = t, 'the repair moves an old early check-in to its check-in day';
  raise exception 'ALL OK';
end $$;
