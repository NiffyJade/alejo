-- Test for sql/052_group_rooms_own_nights.sql (rooms with their own nights and arrival days). Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/052_group_rooms_own_nights.sql execution/test_group_nights.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; ids uuid[];
begin
  insert into hotels (id, slug, name) values (h, 'nights-test', 'Nights Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 4, 30000), (h, 'Apartment', 2, 100000);
  insert into staff_users (hotel_id, email, name, role) values (h, 'nt.staff@test.invalid', 'Front', 'staff');

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'nt.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- 2 Studios for 3 nights (the booking's own dates), 1 Apartment for 5 nights, one payment of 400,000
  r := staff_create_group(h, 'Ada Obi', '08030000001', t, t + 3,
         '[{"type":"Studio","qty":2},{"type":"Apartment","qty":1,"nights":5}]', 'walk-in', false, 400000, 'transfer');
  assert (r ->> 'ok')::boolean and (r ->> 'rooms')::int = 3, 'three rooms: ' || r::text;
  assert (r ->> 'total')::numeric = 2 * 3 * 30000 + 5 * 100000, 'each room is totalled on its own nights: ' || (r ->> 'total');
  assert (r ->> 'nights')::int = 5, 'the longest stay is reported';
  select array_agg((x)::uuid) into ids from jsonb_array_elements_text(r -> 'ids') x;
  reset role;
  assert (select count(distinct group_id) = 1 and count(group_id) = 3 and count(distinct guest_id) = 1 from bookings where id = any(ids)), 'one guest, one group';
  assert (select count(*) = 2 and bool_and(check_in = t and check_out = t + 3) from bookings where id = any(ids) and room_type = 'Studio'), 'the Studios leave on day 3';
  assert (select count(*) = 1 and bool_and(check_in = t and check_out = t + 5) from bookings where id = any(ids) and room_type = 'Apartment'), 'the Apartment leaves on day 5';
  assert (select sum(amount) = 400000 from booking_payments where booking_id = any(ids)), 'the payment is shared';
  assert (select bool_and(paid <= owed) from (select (b.check_out - b.check_in) * b.net_rate as owed,
            (select coalesce(sum(amount), 0) from booking_payments p where p.booking_id = b.id) as paid from bookings b where b.id = any(ids)) x), 'no room is paid more than it owes';

  -- availability counts each room on its own nights: both Apartments are free again on day 5, one is taken until then
  assert rooms_free(h, 'Apartment', t + 4, t + 5) = 1 and rooms_free(h, 'Apartment', t + 5, t + 6) = 2, 'the Apartment frees up on its check-out day';
  assert rooms_free(h, 'Studio', t + 3, t + 4) = 4 and rooms_free(h, 'Studio', t + 2, t + 3) = 2, 'the Studios free up on day 3';

  -- all or nothing, with the lines' own dates: the second Apartment line overlaps the first, a third Apartment does not exist
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'nt.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_group(h, 'Bola', '08030000002', t + 4, t + 6, '[{"type":"Studio","qty":1},{"type":"Apartment","qty":2,"nights":1}]');
  assert r ->> 'reason' = 'sold_out' and r ->> 'room_type' = 'Apartment', 'sold out on those nights: ' || r::text;
  reset role;
  assert not exists (select 1 from guests where hotel_id = h and name = 'Bola'), 'nothing was entered';

  -- bad nights
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'nt.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_create_group(h, 'X', null, t, t + 2, '[{"type":"Studio","qty":1,"nights":0}]')->>'reason' = 'dates', 'zero nights';
  assert staff_create_group(h, 'X', null, t, t + 2, '[{"type":"Studio","qty":1,"nights":"two"}]')->>'reason' = 'dates', 'nights in words';
  assert staff_create_group(h, 'X', null, t, t + 2, '[{"type":"Studio","qty":1,"nights":91}]')->>'reason' = 'dates', 'over 90 nights';
  -- a blank nights is the booking's own check-out
  r := staff_create_group(h, 'Chi', '08030000003', t + 10, t + 12, '[{"type":"Studio","qty":1,"nights":""},{"type":"Studio","qty":1,"nights":1}]');
  assert (r ->> 'ok')::boolean and (r ->> 'total')::numeric = 3 * 30000, 'blank nights follow the booking: ' || r::text;
  reset role;

  -- rooms arriving on different days: 1 Studio today for 2 nights, 1 Studio from t+3 (same length as the booking, 2 nights),
  -- 1 Apartment from t+2 for 4 nights; the guest is here now, so only the room arriving today is checked in
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'nt.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_group(h, 'Dayo', '08030000004', t, t + 2,
         jsonb_build_array(jsonb_build_object('type','Studio','qty',1), jsonb_build_object('type','Studio','qty',1,'check_in',(t + 3)::text),
                           jsonb_build_object('type','Apartment','qty',1,'check_in',(t + 2)::text,'nights',4)), 'walk-in', true, 0, null);
  assert (r ->> 'ok')::boolean and (r ->> 'rooms')::int = 3, 'arrivals on different days: ' || r::text;
  assert (r ->> 'total')::numeric = 2 * 30000 + 2 * 30000 + 4 * 100000, 'each room on its own dates: ' || (r ->> 'total');
  select array_agg((x)::uuid) into ids from jsonb_array_elements_text(r -> 'ids') x;
  reset role;
  assert (select check_in = t and check_out = t + 2 and status = 'checked_in' from bookings where id = any(ids) and room_type = 'Studio' order by check_in limit 1), 'today''s room is in';
  assert (select check_in = t + 3 and check_out = t + 5 and status = 'booked' from bookings where id = any(ids) and room_type = 'Studio' order by check_in desc limit 1), 'the later room keeps the booking''s length';
  assert (select check_in = t + 2 and check_out = t + 6 from bookings where id = any(ids) and room_type = 'Apartment'), 'the Apartment arrives on day 2 for 4 nights';
  assert (select count(distinct group_id) = 1 from bookings where id = any(ids)), 'still one group';

  -- bad arrival dates, and a day in the past
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'nt.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_create_group(h, 'X', null, t, t + 2, '[{"type":"Studio","qty":1,"check_in":"soon"}]')->>'reason' = 'dates', 'not a date';
  assert staff_create_group(h, 'X', null, t, t + 2, '[{"type":"Studio","qty":1,"check_in":"2026-02-31"}]')->>'reason' = 'dates', 'no such day';
  assert staff_create_group(h, 'X', null, t, t + 2, jsonb_build_array(jsonb_build_object('type','Studio','qty',1,'check_in',(t - 8)::text)))->>'reason' = 'dates', 'more than 7 days in the past';
  reset role;
  assert not exists (select 1 from guests where hotel_id = h and name = 'X'), 'nothing entered';

  raise exception 'ALL OK';
end $$;
