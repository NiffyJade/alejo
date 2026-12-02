-- Test for sql/036_discounts.sql. Before 036 is applied, as a DRY RUN with the migration:
--   python -I -X utf8 execution/dry_run_sql.py sql/036_discounts.sql execution/test_discounts.sql
-- After it is applied:  python -I -X utf8 execution/supabase_admin.py sql execution/test_discounts.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; g uuid; g2 uuid; r jsonb; b1 uuid; b2 uuid; b3 uuid; d jsonb; ok boolean; n_guests int;
begin
  insert into hotels (id, slug, name) values (h, 'disc-test', 'Discount Test'), (h2, 'disc-other', 'Other');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 6, 41750), (h, 'Suite', 2, 100000), (h2, 'Standard', 5, 1);
  insert into staff_users (hotel_id, email, name, role) values
    (h, 'disc.staff@test.invalid', 'Front', 'staff'), (h, 'disc.manager@test.invalid', 'Boss', 'manager'), (h, 'disc.owner@test.invalid', 'Owner', 'owner');
  insert into guests (hotel_id, name, phone) values (h, 'Returning Guest', '08031112222') returning id into g;
  insert into guests (hotel_id, name) values (h2, 'Other Hotel Guest') returning id into g2;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- 10% off 3 nights at 41,750: 37,575 a night, 112,725 in all
  r := staff_create_booking(h, 'Ada', '08030000001', 'Standard', t + 1, t + 4, 'walk-in', null, false, 0, null, null, 10, 'regular customer');
  assert (r->>'ok')::boolean and (r->>'discount_percent')::numeric = 10 and (r->>'net_rate')::numeric = 37575 and (r->>'total')::numeric = 112725, '10% off: ' || r::text;
  b1 := (r->>'booking_id')::uuid;
  -- 15% does not divide evenly: the price a night is rounded to the whole naira, and the total is nights x that price
  r := staff_create_booking(h, 'Bola', '08030000002', 'Standard', t + 1, t + 4, 'walk-in', null, false, 0, null, null, 15, null);
  assert (r->>'net_rate')::numeric = 35488 and (r->>'total')::numeric = 106464, '15% off, rounded to the naira: ' || r::text;
  b2 := (r->>'booking_id')::uuid;
  -- no discount: nothing changes
  r := staff_create_booking(h, 'Chi', '08030000003', 'Suite', t + 1, t + 2, 'walk-in', null, false, 0, null, null, 0, null);
  assert (r->>'net_rate')::numeric = 100000 and (r->>'total')::numeric = 100000, 'no discount: full price';
  b3 := (r->>'booking_id')::uuid;
  assert staff_create_booking(h, 'X', null, 'Standard', t + 1, t + 2, 'walk-in', null, false, 0, null, null, 101, null)->>'reason' = 'discount', 'more than 100% refused';
  assert staff_create_booking(h, 'X', null, 'Standard', t + 1, t + 2, 'walk-in', null, false, 0, null, null, -5, null)->>'reason' = 'discount', 'a negative discount refused';
  reset role;
  assert (select discount_percent = 10 and discount_by = 'disc.staff@test.invalid' and discount_reason = 'regular customer' and nightly_rate = 41750 from bookings where id = b1),
         'the list price, the percentage, who and why are all kept';

  -- front desk cap: 10% max; managers and the owner are not limited
  insert into hotel_settings (hotel_id, key, value) values (h, 'DISCOUNT_STAFF_MAX_PERCENT', '10');
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_booking(h, 'Dayo', null, 'Standard', t + 5, t + 6, 'walk-in', null, false, 0, null, null, 20, null);
  assert r->>'reason' = 'discount_limit' and (r->>'max')::numeric = 10, 'front desk above the cap is refused: ' || r::text;
  assert (staff_create_booking(h, 'Dayo', null, 'Standard', t + 5, t + 6, 'walk-in', null, false, 0, null, null, 10, null)->>'ok')::boolean, 'exactly the cap is fine';
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.manager@test.invalid', 'role', 'authenticated')::text, true);
  assert (staff_create_booking(h, 'Eze', null, 'Standard', t + 5, t + 6, 'walk-in', null, false, 0, null, null, 40, 'owner''s friend')->>'ok')::boolean, 'a manager is not limited';

  -- change and remove a discount on an existing stay
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_discount(b3, 50)->>'reason' = 'discount_limit', 'front desk cannot raise a discount above the cap';
  r := staff_set_discount(b3, 8, 'complained about noise');
  assert (r->>'ok')::boolean and (r->>'net_rate')::numeric = 92000 and (r->>'total')::numeric = 92000, 'discount added to an existing stay: ' || r::text;
  r := staff_set_discount(b3, 0);
  assert (r->>'net_rate')::numeric = 100000, 'removed: back to the list price';
  reset role;
  assert (select discount_by is null and discount_reason is null from bookings where id = b3), 'removing a discount clears who and why';
  update bookings set status = 'cancelled' where id = b3;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_discount(b3, 5)->>'reason' = 'closed', 'a cancelled stay cannot be discounted';

  -- paid in full WITH the discount: Ada paid exactly the discounted total, so she owes nothing; Bola paid part and still owes the rest
  reset role;
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, b1, 112725, 'transfer'), (h, b2, 100000, 'transfer');
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.owner@test.invalid', 'role', 'authenticated')::text, true);
  d := earnings_report(h, t, t + 6);
  assert not exists (select 1 from jsonb_array_elements(d->'owed'->'top') x where x->>'name' = 'Ada'), 'Ada paid the discounted total in full: she owes nothing';
  reset role;

  -- Earnings: room sales are the discounted price, and the report says how much was given away
  -- (Ada and Bola, nights t+1..t+3; Chi's stay was cancelled above)
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.owner@test.invalid', 'role', 'authenticated')::text, true);
  d := earnings_report(h, t + 1, t + 3);
  assert (d->'totals'->>'rooms_value')::numeric = 112725 + 106464, 'room sales use the discounted prices (the cancelled Suite stay is not counted): ' || (d->'totals'->>'rooms_value');
  assert (d->'totals'->>'discounts')::numeric = (125250 - 112725) + (125250 - 106464), 'discounts given: ' || (d->'totals'->>'discounts');
  reset role;

  -- the daily summary counts what is still owed at the booked, discounted price (Bola: 106,464 - 100,000)
  update bookings set check_in = t, check_out = t + 3 where id = b2;     -- arriving today
  d := daily_digest(h);
  assert exists (select 1 from jsonb_array_elements(d->'arriving') x where x->>'name' = 'Bola' and (x->>'balance')::numeric = 6464), 'daily summary: Bola still owes 6,464: ' || (d->'arriving')::text;

  -- a returning guest chosen from the search is booked without retyping, and their phone is not duplicated
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.staff@test.invalid', 'role', 'authenticated')::text, true);
  select count(*) into n_guests from guests where hotel_id = h;
  r := staff_create_booking(h, 'Returning Guest', null, 'Standard', t + 8, t + 9, 'phone', null, false, 0, null, g, 0, null);
  assert (r->>'ok')::boolean, 'booked for the chosen guest: ' || r::text;
  reset role;
  assert (select guest_id from bookings where id = (r->>'booking_id')::uuid) = g and (select count(*) from guests where hotel_id = h) = n_guests, 'attached to that guest, no new guest made';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'disc.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_create_booking(h, 'Returning Guest', null, 'Standard', t + 8, t + 9, 'phone', null, false, 0, null, g2, 0, null)->>'reason' = 'not_found', 'another hotel''s guest cannot be used';
  reset role;
  raise exception 'ALL OK';
end $$;
