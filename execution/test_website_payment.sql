-- Test for sql/044_website_payment_on_booking.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/044_website_payment_on_booking.sql execution/test_website_payment.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb;
begin
  -- the bookings already on the system were filled in by the migration
  assert not exists (select 1 from web_bookings w, jsonb_array_elements(case when jsonb_typeof(w.result -> 'bookings') = 'array' then w.result -> 'bookings' else '[]'::jsonb end) x
                     join bookings b on b.id = (x ->> 'id')::uuid where b.web_ref is distinct from w.reference), 'older website bookings are filled in';

  insert into hotels (id, slug, name) values (h, 'webpay-test', 'Web Pay Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 3, 40000);
  insert into web_channels (hotel_id, room_map) values (h, '{"1": {"type": "Standard"}}');

  r := website_book(h, 'FLW-1', 'Ada Obi', '08030000001', null, t + 1, t + 2, '[{"id":"1","qty":2}]', 'flutterwave');
  assert (r ->> 'booked')::boolean, 'booked: ' || r::text;
  assert (select count(*) = 2 and bool_and(web_pay = 'flutterwave' and web_ref = 'FLW-1' and web_proof is null) from bookings where hotel_id = h), 'both rooms say Flutterwave';
  assert not exists (select 1 from booking_payments p join bookings b on b.id = p.booking_id where b.hotel_id = h), 'nothing is marked paid';

  r := website_book(h, 'BANK-2', 'Bola', '08030000002', null, t + 5, t + 6, '[{"id":"1","qty":1}]', 'bank_transfer', null, null, 'https://x.test/p.png');
  assert (select web_pay = 'bank_transfer' and web_proof = 'https://x.test/p.png' from bookings where hotel_id = h and web_ref = 'BANK-2'), 'bank transfer with its receipt';

  -- sold out: no rooms to write on, and the website booking is still recorded without an error
  r := website_book(h, 'FLW-3', 'Chi', '08030000003', null, t + 1, t + 2, '[{"id":"1","qty":2}]', 'flutterwave');
  assert (r ->> 'ok')::boolean and not (r ->> 'booked')::boolean, 'sold out: ' || r::text;
  assert exists (select 1 from web_bookings where hotel_id = h and reference = 'FLW-3'), 'recorded';
  assert (select count(*) from bookings where hotel_id = h) = 3, 'nothing new booked';

  -- a booking made at the desk says nothing about the website
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source)
  select h, guest_id, 'Standard', t + 9, t + 10, 'walk-in' from bookings where hotel_id = h limit 1;
  assert (select web_pay is null and web_ref is null from bookings where hotel_id = h and source = 'walk-in'), 'desk booking is blank';

  raise exception 'ALL OK';
end $$;
