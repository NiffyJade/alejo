-- Test for sql/065_change_dates.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/058_change_checkout.sql sql/065_change_dates.sql execution/test_change_dates.sql
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); em text := 'desk-cd@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; a uuid; b uuid; c uuid; x uuid; ids uuid[]; w uuid[]; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'cd-a', 'CD A'), (h2, 'cd-b', 'CD B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'manager', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 2, 20000), (h, 'Suite', 6, 50000), (h2, 'Studio', 2, 1);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  -- one booked room: the check-in day moves earlier (longer), later (shorter), and both days move together
  r := staff_create_booking(h, 'Amaka', '08030000001', 'Studio', t + 5, t + 7, 'phone', null, false);
  a := (r->>'booking_id')::uuid;
  update bookings set reminder_sent_at = now(), arrival_check_sent_at = now() where id = a;
  r := staff_set_dates(a, t + 3, null);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = 2 and r->>'check_in' = (t + 3)::text and r->>'check_out' = (t + 7)::text, 'earlier check-in: ' || r::text;
  assert (select check_in from bookings where id = a) = t + 3 and (select check_out from bookings where id = a) = t + 7, 'stored';
  assert (select reminder_sent_at from bookings where id = a) is null and (select arrival_check_sent_at from bookings where id = a) is null, 'arrival reminders start again for the new day';
  assert exists (select 1 from activity_log where hotel_id = h and object_id = a::text and action = 'dates_changed'), 'logged';
  update bookings set reminder_sent_at = now() where id = a;
  r := staff_set_dates(a, null, t + 8);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = 1, 'only the check-out: ' || r::text;
  assert (select reminder_sent_at from bookings where id = a) is not null, 'a new check-out day leaves the arrival reminder alone';
  r := staff_set_dates(a, t + 6, null);
  assert (r->>'nights_changed')::int = -3 and (select check_in from bookings where id = a) = t + 6, 'later check-in is shorter: ' || r::text;
  r := staff_set_dates(a, t + 10, t + 12);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = 0 and (select check_in from bookings where id = a) = t + 10, 'both days, far away: ' || r::text;
  assert (staff_set_dates(a, t + 10, t + 12)->>'nights_changed')::int = 0, 'no change';

  -- days that do not work
  assert staff_set_dates(a, t + 12, null)->>'reason' = 'dates', 'check-in on the check-out day';
  assert staff_set_dates(a, t + 13, null)->>'reason' = 'dates', 'check-in after the check-out day';
  assert staff_set_dates(a, null, t + 10)->>'reason' = 'dates', 'check-out on the check-in day';
  assert staff_set_dates(a, t - 8, null)->>'reason' = 'dates', 'check-in more than 7 days ago';
  assert staff_set_dates(a, t + 10, t + 200)->>'reason' = 'dates', 'at most 90 nights';

  -- a guest in house: check-in can be corrected backwards, not into the future
  r := staff_create_booking(h, 'Chidera', '08030000002', 'Suite', t - 2, t + 4, 'walk-in', null, true);
  b := (r->>'booking_id')::uuid;
  r := staff_set_dates(b, t - 4, null);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = 2 and (select status from bookings where id = b) = 'checked_in', 'in house, arrived earlier: ' || r::text;
  assert staff_set_dates(b, t + 1, null)->>'reason' = 'dates', 'in house: check-in cannot be tomorrow';
  assert staff_set_dates(b, null, t - 1)->>'reason' = 'dates', 'in house: check-out not before today';

  -- sold out on the NEW night only: Studio has 2 rooms, both taken on t+20
  perform staff_create_booking(h, 'Holder 1', '08030000003', 'Studio', t + 20, t + 21, 'phone', null, false);
  perform staff_create_booking(h, 'Holder 2', '08030000004', 'Studio', t + 20, t + 21, 'phone', null, false);
  r := staff_create_booking(h, 'Late', '08030000005', 'Studio', t + 21, t + 23, 'phone', null, false);
  c := (r->>'booking_id')::uuid;
  r := staff_set_dates(c, t + 20, null);
  assert r->>'ok' = 'false' and r->>'reason' = 'sold_out' and r->>'room_type' = 'Studio', 'sold out on the added night: ' || r::text;
  assert (select check_in from bookings where id = c) = t + 21, 'not moved';
  r := staff_set_dates(c, t + 22, null);
  assert r->>'ok' = 'true', 'shorter is always fine: ' || r::text;

  -- a room number used by someone else on the added night
  r := staff_create_booking(h, 'Rooms', '08030000006', 'Suite', t + 30, t + 32, 'phone', 'S1', false);
  x := (r->>'booking_id')::uuid;
  r := staff_create_booking(h, 'Neighbour', '08030000007', 'Suite', t + 28, t + 30, 'phone', 'S1', false);
  assert r->>'ok' = 'true', 'neighbour: ' || r::text;
  assert staff_set_dates(x, t + 29, null)->>'reason' = 'room_taken', 'the room number is used on that night';
  update bookings set room_number = 'S2' where id = x;
  assert staff_set_dates(x, t + 29, null)->>'ok' = 'true', 'a free number works';

  -- one room of a booking of several moves on its own; the others stay
  r := staff_create_group(h, 'Big Family', '08030000008', t + 40, t + 43, '[{"type":"Suite","qty":3}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  assert array_length(ids, 1) = 3, 'three rooms: ' || r::text;
  r := staff_set_dates(ids[2], t + 41, t + 44);
  assert r->>'ok' = 'true' and (select check_in from bookings where id = ids[2]) = t + 41, 'one room moved: ' || r::text;
  assert (select count(*) from bookings where id in (ids[1], ids[3]) and check_in = t + 40 and check_out = t + 43) = 2, 'the others did not move';
  assert (select group_id from bookings where id = ids[2]) = (select group_id from bookings where id = ids[1]), 'still the same booking';

  -- every room of it: the check-in day moves for all
  r := staff_set_dates_all(ids[1], t + 39, null);
  assert r->>'ok' = 'true' and (r->>'rooms')::int = 3, 'all three: ' || r::text;
  assert (select count(*) from bookings where id = any(ids) and check_in = t + 39) = 3, 'every room arrives on the new day';
  assert (select check_out from bookings where id = ids[2]) = t + 44 and (select check_out from bookings where id = ids[1]) = t + 43, 'check-outs left alone';
  r := staff_set_dates_all(ids[3], t + 38, t + 45);
  assert r->>'ok' = 'true' and (select count(*) from bookings where id = any(ids) and check_in = t + 38 and check_out = t + 45) = 3, 'both days for all: ' || r::text;
  assert (select count(*) from activity_log where hotel_id = h and action = 'dates_changed' and object_id = any(array(select i::text from unnest(ids) i))) >= 6, 'each room is logged';

  -- all or nothing: Suite has 6 rooms; fill the night before and one room cannot move
  perform staff_create_group(h, 'Fill', '08030000009', t + 37, t + 38, '[{"type":"Suite","qty":4}]', 'walk-in');
  r := staff_set_dates_all(ids[1], t + 37, null);
  assert r->>'ok' = 'false' and r->>'reason' = 'sold_out' and r->>'room_type' = 'Suite', 'three more rooms do not fit: ' || r::text;
  assert (select count(*) from bookings where id = any(ids) and check_in = t + 38) = 3, 'no room was moved';

  -- a finished or cancelled room cannot change; one of the booking already out is left alone
  perform staff_set_status(ids[3], 'checkin');
  perform staff_set_status(ids[3], 'checkout');
  assert staff_set_dates(ids[3], t + 36, null)->>'reason' = 'done', 'a finished stay cannot change';
  r := staff_set_dates_all(ids[1], null, t + 46);
  assert r->>'ok' = 'true' and (r->>'rooms')::int = 2, 'two rooms still in the stay: ' || r::text;

  -- a stranger is refused; another hotel's booking is not found
  perform set_config('request.jwt.claims', json_build_object('email', 'nobody@test.invalid', 'role', 'authenticated')::text, true);
  begin perform staff_set_dates(a, t + 11, null); denied := false; exception when others then denied := true; end;
  assert denied, 'a stranger is refused';
  begin perform staff_set_dates_all(a, t + 11, null); denied := false; exception when others then denied := true; end;
  assert denied, 'a stranger is refused for all rooms too';
  insert into staff_users (email, name, role, hotel_id) values ('desk-cd2@test.invalid', 'Other', 'manager', h2);
  perform set_config('request.jwt.claims', json_build_object('email', 'desk-cd2@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_dates(a, t + 11, null)->>'reason' = 'not_found', 'another hotel''s stay is not found';
  assert staff_set_dates_all(a, t + 11, null)->>'reason' = 'not_found', 'another hotel''s booking is not found';

  raise exception 'ALL OK';
end $$;
