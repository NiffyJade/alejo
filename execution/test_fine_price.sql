-- Test for sql/067_fine_agreed_price.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/067_fine_agreed_price.sql execution/test_fine_price.sql
do $$
declare
  h uuid := gen_random_uuid(); m text := 'fine-o@test.invalid'; t date := (now() at time zone 'Africa/Lagos')::date;
  r jsonb; a uuid; b uuid; ids uuid[]; s numeric; paid numeric; e jsonb;
begin
  insert into hotels (id, slug, name) values (h, 'fine-a', 'Fine A');
  insert into staff_users (email, name, role, hotel_id) values (m, 'Owner', 'owner', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Suite', 8, 100000);
  perform set_config('request.jwt.claims', json_build_object('email', m, 'role', 'authenticated')::text, true);

  -- 100,000 over 3 nights (33,333.3333 a night) is exactly 100,000.00 in all, through the discount function
  r := staff_create_booking(h, 'Amaka', '08030000001', 'Suite', t, t + 3, 'walk-in', null, true);
  a := (r->>'booking_id')::uuid;
  r := staff_set_discount(a, 0, 'agreed total', 33333.3333);
  assert r->>'ok' = 'true' and (r->>'total')::numeric = 100000.00, 'total through staff_set_discount: ' || r::text;
  assert (select net_rate from bookings where id = a) = 33333.3333 and (select agreed_rate from bookings where id = a) = 33333.3333, 'stored to 4 decimals';
  -- paying exactly that leaves nothing owed anywhere
  perform staff_record_payment(a, 100000, 'cash');
  select coalesce(sum(amount), 0) into paid from booking_payments where booking_id = a;
  assert paid = 100000, 'paid in full: ' || paid::text;
  e := earnings_report(h, t, t + 3);
  assert (e->'owed'->>'count')::int = 0 and (e->'owed'->>'total')::numeric = 0, 'nothing is owed: ' || (e->'owed')::text;
  assert (e->'totals'->>'rooms_value')::numeric = 100000.00, 'rooms value for the stay: ' || (e->'totals'->>'rooms_value');

  -- the same through a new booking
  r := staff_create_booking(h, 'Chidi', '08030000002', 'Suite', t + 10, t + 17, 'phone', null, false, 0, null, null, 0, null, 350000.01 / 7);
  assert r->>'ok' = 'true' and (r->>'total')::numeric = 350000.01, '7 nights, 350,000.01 in all: ' || r::text;
  r := staff_create_booking(h, 'Ngozi', '08030000003', 'Suite', t + 10, t + 11, 'phone', null, false, 0, null, null, 0, null, 100000.01);
  assert r->>'ok' = 'false' and r->>'reason' = 'price', 'above the normal price is still refused: ' || r::text;

  -- rooms of one booking: a total over three rooms for one night, split by the kobo (one room 66,666.66, two 66,666.67)
  r := staff_create_group(h, 'Raji', '08030000004', t + 20, t + 21, '[{"type":"Suite","qty":1,"price":66666.66},{"type":"Suite","qty":2,"price":66666.67}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  select sum(round(net_rate * (check_out - check_in), 2)) into s from bookings where id = any(ids);
  assert array_length(ids, 1) = 3 and s = 200000.00, 'three rooms add up to 200,000.00: ' || s::text;

  -- three nights at a repeating rate, split over two rooms by the kobo: 1 room at 33,333.3333 and 1 at 33,333.6667 a night = 100,000 and 100,001
  r := staff_create_group(h, 'Pair', '08030000005', t + 30, t + 33, '[{"type":"Suite","qty":1,"price":33333.3333},{"type":"Suite","qty":1,"price":33333.6667}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  select sum(round(net_rate * (check_out - check_in), 2)) into s from bookings where id = any(ids);
  assert s = 200001.00, 'two rooms of three nights: ' || s::text;

  -- an upgrade that keeps the price keeps the 4 decimals; the guest profile and the payment spread round to the kobo
  perform staff_set_discount(a, 0, null, 33333.3333);
  assert exists (select 1 from jsonb_array_elements(staff_guest_profile(h, (select guest_id from bookings where id = a))->'stays') x where (x->>'total')::numeric = 100000.00), 'guest profile total';

  raise exception 'ALL OK';
end $$;
