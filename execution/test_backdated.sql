-- Test for sql/056_backdated_bookings.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/056_backdated_bookings.sql execution/test_backdated.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); em text := 'desk-back@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; b uuid; n int; denied boolean; s text; ids jsonb;
begin
  insert into hotels (id, slug, name) values (h, 'back-a', 'Back A'), (h2, 'back-b', 'Back B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'staff', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 2, 30000), (h, 'Studio', 5, 20000);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  -- ---- a guest who arrived yesterday and is still here
  r := staff_create_booking(h, 'Yesterday Guest', '08030000001', 'Standard', t - 1, t + 1, 'walk-in', null, true, 30000, 'Transfer');
  assert r->>'ok' = 'true' and r->>'status' = 'checked_in' and (r->>'late')::boolean, 'arrived yesterday, checked in: ' || r::text;
  b := (r->>'booking_id')::uuid;
  assert (select status from bookings where id = b) = 'checked_in', 'stored as checked in';
  assert ((select checked_in_at from bookings where id = b) at time zone 'Africa/Lagos')::date = t - 1, 'checked in on the arrival day, not now';
  assert (select check_in from bookings where id = b) = t - 1, 'the dates are the real ones';
  assert (r->>'total')::numeric = 60000, 'two nights are charged';
  assert (select count(*) from activity_log where object_id = b::text and action = 'booking_created' and summary like '%checked in at once%recorded late') = 1, 'the log says it was recorded late';
  assert (select count(*) from staff_alerts where booking_id = b and kind = 'booked') = 1, 'the staff group is told once';

  -- ---- checking that guest out later works as usual
  r := staff_set_status(b, 'checkout');
  assert r->>'ok' = 'true' and (select status from bookings where id = b) = 'checked_out', 'normal check-out';

  -- ---- how far back
  assert staff_create_booking(h, 'Old', null, 'Studio', t - 7, t - 5, 'walk-in', null, false, 0, null, null, 0, null, null, true)->>'ok' = 'true', 'seven days back is allowed';
  assert staff_create_booking(h, 'Too old', null, 'Studio', t - 8, t - 6)->>'reason' = 'dates', 'eight days back is refused';
  assert staff_create_booking(h, 'Backwards', null, 'Studio', t - 1, t - 1)->>'reason' = 'dates', 'check-out must be after check-in';

  -- ---- a guest who has already gone
  r := staff_create_booking(h, 'Gone Guest', null, 'Studio', t - 3, t - 1, 'walk-in', null, false, 40000, 'Cash', null, 0, null, null, true);
  assert r->>'ok' = 'true' and r->>'status' = 'checked_out', 'entered as left';
  b := (r->>'booking_id')::uuid;
  assert (select status from bookings where id = b) = 'checked_out' and ((select checked_in_at from bookings where id = b) at time zone 'Africa/Lagos')::date = t - 3
     and ((select checked_out_at from bookings where id = b) at time zone 'Africa/Lagos')::date = t - 1, 'in and out on their real days';
  assert (select count(*) from activity_log where object_id = b::text and summary like '%already checked out, recorded late') = 1, 'the log says already checked out and late';
  assert staff_create_booking(h, 'Not gone', null, 'Studio', t - 2, t + 1, 'walk-in', null, false, 0, null, null, 0, null, null, true)->>'reason' = 'not_left', 'cannot have left before the check-out day';
  r := staff_create_booking(h, 'Left today', null, 'Studio', t - 1, t, 'walk-in', null, false, 0, null, null, 0, null, null, true);
  assert r->>'status' = 'checked_out', 'left today is allowed';
  assert (select count(*) from bookings where id = b and status = 'checked_out') = 1 and rooms_free(h, 'Studio', t, t + 1) = 5, 'a guest who has left holds no room';

  -- ---- arrival in the future still cannot be checked in
  assert staff_create_booking(h, 'Soon', null, 'Studio', t + 1, t + 2, 'walk-in', null, true)->>'reason' = 'not_today', 'a future arrival cannot be checked in';
  r := staff_create_booking(h, 'Today', null, 'Studio', t, t + 1, 'walk-in', null, true);
  assert r->>'ok' = 'true' and not (r->>'late')::boolean, 'today is not late';
  assert (select count(*) from activity_log where object_id = (r->>'booking_id') and summary like '%recorded late%') = 0, 'and the log does not say late';

  -- ---- rooms: only the nights from today on can run out
  perform staff_create_booking(h, 'F1', null, 'Standard', t + 5, t + 6);
  perform staff_create_booking(h, 'F2', null, 'Standard', t + 5, t + 6);
  assert staff_create_booking(h, 'Full', null, 'Standard', t + 5, t + 6)->>'reason' = 'sold_out', 'future nights are still protected';
  r := staff_create_booking(h, 'Past in a full week', null, 'Standard', t - 3, t - 1, 'walk-in', null, false, 0, null, null, 0, null, null, true);
  assert r->>'ok' = 'true', 'a stay wholly in the past is history: it is never refused for lack of rooms';
  -- fill tonight, then one that began yesterday and runs into tonight is refused
  perform staff_create_booking(h, 'Tonight 1', null, 'Standard', t, t + 1);
  perform staff_create_booking(h, 'Tonight 2', null, 'Standard', t, t + 1);
  assert staff_create_booking(h, 'Yesterday into tonight', null, 'Standard', t - 1, t + 1, 'walk-in', null, true)->>'reason' = 'sold_out', 'the nights from today are checked';
  r := staff_create_booking(h, 'Yesterday only', null, 'Standard', t - 1, t, 'walk-in', null, true);
  assert r->>'ok' = 'true', 'a stay that ended this morning needs no room tonight';

  -- ---- several rooms
  r := staff_create_group(h, 'Group Guest', '08030000009', t - 2, t, '[{"type":"Studio","qty":2}]', 'walk-in', false, 0, null, null, null, true);
  assert r->>'ok' = 'true' and (select count(*) from bookings where id in (select (jsonb_array_elements_text(r->'ids'))::uuid) and status = 'checked_out') = 2, 'two rooms entered as left';
  r := staff_create_group(h, 'Group Here', '08030000008', t - 1, t + 2, '[{"type":"Studio","qty":2}]', 'walk-in', true);
  assert r->>'ok' = 'true' and (select count(*) from bookings where id in (select (jsonb_array_elements_text(r->'ids'))::uuid) and status = 'checked_in') = 2, 'two rooms checked in on their arrival day';
  r := staff_create_group(h, 'Group Mixed', '08030000007', t - 2, t, ('[{"type":"Studio","qty":1},{"type":"Studio","qty":1,"check_in":"' || t || '","nights":2}]')::jsonb, 'walk-in', true, 0, null, null, null, true);
  assert r->>'ok' = 'true', 'mixed: ' || r::text;
  assert (select count(*) from bookings where id in (select (jsonb_array_elements_text(r->'ids'))::uuid) and status = 'checked_out') = 1
     and (select count(*) from bookings where id in (select (jsonb_array_elements_text(r->'ids'))::uuid) and status = 'checked_in') = 1, 'the room that has left is out, the one arriving today is in';
  assert staff_create_group(h, 'Too old group', null, t - 9, t - 8, '[{"type":"Studio","qty":1}]')->>'reason' = 'dates', 'a group is held to the same limit';

  -- ---- the same rules of access as before
  reset role; set local role anon;
  denied := false; begin perform staff_create_booking(h, 'X', null, 'Studio', t, t + 1); exception when insufficient_privilege then denied := true; end;
  assert denied, 'visitors cannot book';
  reset role; set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'stranger@test.invalid', 'role', 'authenticated')::text, true);
  denied := false; begin perform staff_create_booking(h, 'X', null, 'Studio', t - 1, t); exception when insufficient_privilege then denied := true; end;
  assert denied, 'someone from another hotel cannot book, back-dated or not';
  reset role;

  raise exception 'ALL OK';
end $$;
