-- Test for sql/058_change_checkout.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/058_change_checkout.sql execution/test_change_checkout.sql
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); em text := 'desk-co@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; a uuid; b uuid; c uuid; d uuid; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'co-a', 'CO A'), (h2, 'co-b', 'CO B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'manager', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 2, 70000), (h2, 'Studio', 2, 1);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  -- a guest who has been in house for a week and was booked for 17 nights: shorten to 14
  r := staff_create_booking(h, 'Chidera', '08030000001', 'Studio', t - 6, t + 11, 'phone', null, true);
  assert r->>'ok' = 'true', 'created: ' || r::text;
  a := (r->>'booking_id')::uuid;
  assert (select check_out - check_in from bookings where id = a) = 17, '17 nights';
  update bookings set checkout_reminder_sent_at = now() where id = a;
  r := staff_set_checkout(a, t + 8);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = -3 and r->>'check_out' = (t + 8)::text, 'shortened by three nights: ' || r::text;
  assert (select check_out from bookings where id = a) = t + 8 and (select status from bookings where id = a) = 'checked_in', 'stored, still in house';
  assert (select checkout_reminder_sent_at from bookings where id = a) is null, 'the reminder will be sent for the new last day';
  assert exists (select 1 from activity_log where hotel_id = h and object_id = a::text and action = 'dates_changed'), 'logged';

  -- the same day again changes nothing
  assert (staff_set_checkout(a, t + 8)->>'nights_changed')::int = 0, 'no change';

  -- not before today for someone in house; not on or before check-in; not more than 90 nights
  assert staff_set_checkout(a, t - 1)->>'reason' = 'dates', 'in house: not before today';
  assert staff_set_checkout(a, t - 6)->>'reason' = 'dates', 'not on the check-in day';
  assert staff_set_checkout(a, null)->>'reason' = 'dates', 'a date is needed';
  assert staff_set_checkout(a, t + 200)->>'reason' = 'dates', 'at most 90 nights';

  -- longer: needs a free room of the type for the added nights (two rooms in all; two other guests hold both from t+9)
  r := staff_create_booking(h, 'Other', '08030000002', 'Studio', t + 9, t + 12, 'phone', null, false);
  b := (r->>'booking_id')::uuid;
  r := staff_create_booking(h, 'Third', '08030000003', 'Studio', t + 9, t + 12, 'phone', null, false);
  assert r->>'ok' = 'true', 'second other booking fits';
  d := (r->>'booking_id')::uuid;
  r := staff_set_checkout(a, t + 9);
  assert r->>'ok' = 'true' and (r->>'nights_changed')::int = 1, 'one more night is free: ' || r::text;
  r := staff_set_checkout(a, t + 10);
  assert r->>'reason' = 'sold_out', 'both rooms are held on the next night: ' || r::text;
  assert (select check_out from bookings where id = a) = t + 9, 'and the stay is as it was';

  -- a room number is not taken from someone else (a room is free, but number 101 is held)
  perform staff_cancel_booking(d, 'test', false);
  update bookings set room_number = '101' where id = a;
  update bookings set room_number = '101' where id = b;
  assert staff_set_checkout(a, t + 10)->>'reason' = 'room_taken', 'room number clash is refused';
  update bookings set room_number = '102' where id = b;
  assert staff_set_checkout(a, t + 10)->>'ok' = 'true', 'with a different number it works';

  -- a stay not yet arrived can be moved too; a finished or cancelled one cannot
  r := staff_create_booking(h, 'Later', '08030000004', 'Studio', t + 20, t + 22, 'phone', null, false);
  c := (r->>'booking_id')::uuid;
  assert (staff_set_checkout(c, t + 21)->>'nights_changed')::int = -1, 'booked stay shortened';
  perform staff_set_status(a, 'checkout');
  assert staff_set_checkout(a, t + 5)->>'reason' = 'done', 'a finished stay cannot change';
  perform staff_cancel_booking(c, 'test', false);
  assert staff_set_checkout(c, t + 23)->>'reason' = 'done', 'a cancelled stay cannot change';

  -- another hotel's stay is not found; a stranger is refused
  perform set_config('request.jwt.claims', json_build_object('email', 'nobody@test.invalid', 'role', 'authenticated')::text, true);
  begin perform staff_set_checkout(b, t + 12); denied := false; exception when others then denied := true; end;
  assert denied, 'a stranger is refused';
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);
  insert into staff_users (email, name, role, hotel_id) values ('desk-co2@test.invalid', 'Other', 'staff', h2);
  perform set_config('request.jwt.claims', json_build_object('email', 'desk-co2@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_checkout(b, t + 12)->>'reason' = 'not_found', 'another hotel''s stay is not found';

  raise exception 'ALL OK';
end $$;
