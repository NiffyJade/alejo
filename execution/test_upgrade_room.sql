-- Test for sql/066_upgrade_room.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/066_upgrade_room.sql execution/test_upgrade_room.sql
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); m text := 'up-m@test.invalid'; f text := 'up-f@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; a uuid; b uuid; c uuid; d uuid; e uuid; x uuid; ids uuid[]; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'up-a', 'UP A'), (h2, 'up-b', 'UP B');
  insert into staff_users (email, name, role, hotel_id) values (m, 'Boss', 'manager', h), (f, 'Front', 'staff', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate, active) values (h, 'Studio', 4, 20000, true), (h, 'Suite', 3, 50000, true), (h, 'Old Wing', 2, 30000, false), (h2, 'Suite', 2, 1, true);
  insert into hotel_settings (hotel_id, key, value) values (h, 'DISCOUNT_STAFF_MAX_PERCENT', '10');
  perform set_config('request.jwt.claims', json_build_object('email', m, 'role', 'authenticated')::text, true);

  -- the new room's price: a booked Studio stay of 2 nights becomes a Suite; the old room number goes; a payment stays
  r := staff_create_booking(h, 'Amaka', '08030000001', 'Studio', t + 5, t + 7, 'phone', 'ST1', false, 10000, 'cash');
  a := (r->>'booking_id')::uuid;
  assert r->>'ok' = 'true' and (select paid from (select coalesce(sum(amount), 0) paid from booking_payments where booking_id = a) q) = 10000, 'booked with a deposit: ' || r::text;
  r := staff_set_room_type(a, 'Suite');
  assert r->>'ok' = 'true' and r->>'room_type' = 'Suite' and (r->>'net_rate')::numeric = 50000 and (r->>'total')::numeric = 100000 and (r->>'was_rate')::numeric = 20000, 'upgraded at the new price: ' || r::text;
  assert (select room_type from bookings where id = a) = 'Suite' and (select nightly_rate from bookings where id = a) = 50000 and (select room_number from bookings where id = a) is null, 'stored, room number cleared';
  assert (select coalesce(sum(amount), 0) from booking_payments where booking_id = a) = 10000, 'the payment is untouched';
  assert exists (select 1 from activity_log where hotel_id = h and object_id = a::text and action = 'room_changed' and summary like 'Moved Amaka from Studio to Suite%'), 'logged';

  -- the same type, an unknown type, a switched-off type
  assert staff_set_room_type(a, 'Suite')->>'reason' = 'same_type', 'same type';
  assert staff_set_room_type(a, 'Penthouse')->>'reason' = 'room_type', 'unknown type';
  assert staff_set_room_type(a, 'Old Wing')->>'reason' = 'room_type', 'a type that is switched off';

  -- a percentage discount follows the guest; an agreed price does not
  r := staff_create_booking(h, 'Percent', '08030000002', 'Studio', t + 10, t + 12, 'phone', null, false);
  b := (r->>'booking_id')::uuid;
  perform staff_set_discount(b, 10, 'regular');
  r := staff_set_room_type(b, 'Suite');
  assert (r->>'net_rate')::numeric = 45000 and (select discount_percent from bookings where id = b) = 10, '10% off the Suite: ' || r::text;
  r := staff_create_booking(h, 'Agreed', '08030000003', 'Studio', t + 10, t + 12, 'phone', null, false);
  c := (r->>'booking_id')::uuid;
  perform staff_set_discount(c, 0, 'deal', 15000);
  assert (select net_rate from bookings where id = c) = 15000, 'agreed price set';
  r := staff_set_room_type(c, 'Suite');
  assert (r->>'net_rate')::numeric = 50000 and (select agreed_rate from bookings where id = c) is null and (select discount_percent from bookings where id = c) = 0, 'the agreed price was for the old room: ' || r::text;

  -- a free upgrade: the guest keeps paying 20,000 a night in a Suite
  r := staff_create_booking(h, 'Free', '08030000004', 'Studio', t + 15, t + 17, 'phone', null, false);
  d := (r->>'booking_id')::uuid;
  r := staff_set_room_type(d, 'Suite', true);
  assert r->>'ok' = 'true' and (r->>'net_rate')::numeric = 20000 and (r->>'total')::numeric = 40000, 'price kept: ' || r::text;
  assert (select agreed_rate from bookings where id = d) = 20000 and (select discount_percent from bookings where id = d) = 60
     and (select discount_reason from bookings where id = d) = 'Upgrade from Studio, price kept' and (select discount_by from bookings where id = d) = m, 'stored as an agreed price';
  -- keeping the price on a move DOWN is not a thing: the cheaper room's price applies
  r := staff_set_room_type(d, 'Studio', true);
  assert r->>'ok' = 'true' and (r->>'net_rate')::numeric = 20000 and (select agreed_rate from bookings where id = d) is null, 'back down: ' || r::text;

  -- front desk is held to the discount limit (10%) for a free upgrade of 60%; a normal upgrade is fine for them
  r := staff_create_booking(h, 'Desk', '08030000005', 'Studio', t + 20, t + 22, 'phone', null, false);
  e := (r->>'booking_id')::uuid;
  perform set_config('request.jwt.claims', json_build_object('email', f, 'role', 'authenticated')::text, true);
  r := staff_set_room_type(e, 'Suite', true);
  assert r->>'ok' = 'false' and r->>'reason' = 'discount_limit' and (r->>'max')::numeric = 10, 'front desk cannot give 60% off: ' || r::text;
  assert (select room_type from bookings where id = e) = 'Studio', 'not moved';
  r := staff_set_room_type(e, 'Suite');
  assert r->>'ok' = 'true' and (r->>'net_rate')::numeric = 50000, 'front desk can upgrade at the new price: ' || r::text;
  perform set_config('request.jwt.claims', json_build_object('email', m, 'role', 'authenticated')::text, true);

  -- a room number: refused when another stay has it on those nights, taken when free
  r := staff_create_booking(h, 'Neighbour', '08030000006', 'Suite', t + 30, t + 33, 'phone', 'S1', false);
  assert r->>'ok' = 'true', 'neighbour: ' || r::text;
  r := staff_create_booking(h, 'Mover', '08030000007', 'Studio', t + 31, t + 32, 'phone', 'ST2', false);
  x := (r->>'booking_id')::uuid;
  assert staff_set_room_type(x, 'Suite', false, 'S1')->>'reason' = 'room_taken', 'the number is used';
  assert (select room_type from bookings where id = x) = 'Studio' and (select room_number from bookings where id = x) = 'ST2', 'not moved, number kept';
  r := staff_set_room_type(x, 'Suite', false, 'S2');
  assert r->>'ok' = 'true' and (select room_number from bookings where id = x) = 'S2', 'a free number is taken';

  -- sold out for the new type on the stay's nights stops it. Suite has 3 rooms.
  ids := array(select (jsonb_array_elements_text(staff_create_group(h, 'Fill', '08030000008', t + 40, t + 41, '[{"type":"Suite","qty":3}]', 'walk-in')->'ids'))::uuid);
  r := staff_create_booking(h, 'Wants Suite', '08030000009', 'Studio', t + 40, t + 42, 'phone', null, false);
  x := (r->>'booking_id')::uuid;
  r := staff_set_room_type(x, 'Suite');
  assert r->>'ok' = 'false' and r->>'reason' = 'sold_out' and r->>'room_type' = 'Suite', 'no suite free on the first night: ' || r::text;
  assert (select room_type from bookings where id = x) = 'Studio', 'not moved';

  -- a guest in house: it works, and nights already past do not count (the suites were full on an earlier night)
  r := staff_create_booking(h, 'Here', '08030000010', 'Studio', t - 2, t + 3, 'walk-in', null, true);
  x := (r->>'booking_id')::uuid;
  r := staff_set_room_type(x, 'Suite');
  assert r->>'ok' = 'true' and (select status from bookings where id = x) = 'checked_in' and (select room_type from bookings where id = x) = 'Suite', 'in house: ' || r::text;

  -- finished stays cannot change; a stranger is refused; another hotel's stay is not found
  perform staff_set_status(x, 'checkout');
  assert staff_set_room_type(x, 'Studio')->>'reason' = 'done', 'a finished stay cannot change';
  perform set_config('request.jwt.claims', json_build_object('email', 'nobody@test.invalid', 'role', 'authenticated')::text, true);
  begin perform staff_set_room_type(a, 'Studio'); denied := false; exception when others then denied := true; end;
  assert denied, 'a stranger is refused';
  insert into staff_users (email, name, role, hotel_id) values ('up-other@test.invalid', 'Other', 'manager', h2);
  perform set_config('request.jwt.claims', json_build_object('email', 'up-other@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_room_type(a, 'Suite')->>'reason' = 'not_found', 'another hotel''s stay is not found';

  raise exception 'ALL OK';
end $$;
