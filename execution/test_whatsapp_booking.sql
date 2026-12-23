-- Test for sql/074_whatsapp_booking.sql. Dry run with the migrations (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/073_whatsapp.sql sql/074_whatsapp_booking.sql execution/test_whatsapp_booking.sql
-- Rolled back at the end: a PASS looks like  PASS: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; denied boolean; hh text := 'test-hash-' || gen_random_uuid(); oref text := 'watest-wa-aaaaaaaaaa'; k text;
begin
  insert into hotels (id, slug, name) values (h, 'watest', 'Wa Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 2, 30000);
  insert into web_channels (hotel_id, origins, room_map, flw_hash) values (h, array['https://example.com'], '{"1":{"type":"Studio","rate":30750,"name":"Studio Apartment"}}', hh);

  -- the tables and the key column are private
  set local role authenticated;
  denied := false; begin perform count(*) from whatsapp_orders; exception when insufficient_privilege then denied := true; end;
  assert denied, 'orders are private';
  denied := false; begin perform count(*) from whatsapp_drafts; exception when insufficient_privilege then denied := true; end;
  assert denied, 'drafts are private';
  denied := false; begin perform wa_order_complete(h, oref, 100); exception when insufficient_privilege then denied := true; end;
  assert denied, 'only the webhook function may book a paid order';
  reset role;

  assert wa_order_complete(h, 'watest-wa-unknown', 100) ->> 'reason' = 'unknown', 'a reference we never made is refused';

  -- 1) paid in full: the booking is written, the guest gets a confirmation, staff get the alert worded for WhatsApp
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, email, check_in, check_out, rooms, amount, expires_at)
  values (oref, h, '2348030000001', '999', 'Ada Obi', 'a@example.test', t + 1, t + 3, '[{"id":"1","qty":1}]', 61500, now() + interval '30 minutes');
  r := wa_order_complete(h, oref, 61500);
  assert (r ->> 'booked')::boolean, 'booked: ' || r::text;
  assert r ->> 'wa_id' = '2348030000001' and r ->> 'number_id' = '999', 'who to tell: ' || r::text;
  assert r ->> 'message' like 'Payment received, thank you Ada. Your booking is confirmed%Studio Apartment%(2 nights)%Paid: ₦61,500%Reference: %', 'guest message: ' || (r ->> 'message');
  assert r ->> 'alert' like 'WhatsApp booking: %Ada Obi%+2348030000001%The guest paid on WhatsApp (Flutterwave).%Ref watest-wa-aaaaaaaaaa%', 'staff alert: ' || (r ->> 'alert');
  assert (select status = 'booked' from whatsapp_orders where whatsapp_orders.ref = oref), 'order is booked';
  assert (select count(*) = 1 and bool_and(source = 'online' and web_ref = 'watest-wa-aaaaaaaaaa') from bookings where hotel_id = h), 'one booking, tied to the payment reference';
  assert (select phone = '+2348030000001' from guests where hotel_id = h), 'the guest is the WhatsApp number';
  -- the payment itself is recorded the usual way, over the booking
  r := flw_receive(hh, '9001', oref, 61500, 'NGN', 'successful', 'Ada Obi', '+2348030000001');
  assert r ->> 'state' = 'recorded', 'recorded: ' || r::text;
  assert (select sum(amount) = 61500 and bool_and(method = 'flutterwave') from booking_payments where hotel_id = h), 'payment on the booking';
  -- a second webhook for the same payment changes nothing and sends nothing
  r := wa_order_complete(h, oref, 61500);
  assert (r ->> 'duplicate')::boolean and r ->> 'message' is null, 'a repeat is quiet: ' || r::text;
  assert (select count(*) = 1 from bookings where hotel_id = h), 'still one booking';

  -- 2) a payment smaller than the order is not booked (staff are told by the webhook's own "paid but not booked" follow-up)
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, check_in, check_out, rooms, amount, expires_at)
  values ('watest-wa-bbbbbbbbbb', h, '2348030000002', '999', 'Bayo K', t + 5, t + 6, '[{"id":"1","qty":1}]', 30750, now() + interval '30 minutes');
  r := wa_order_complete(h, 'watest-wa-bbbbbbbbbb', 1000);
  assert not (r ->> 'booked')::boolean and r ->> 'reason' = 'short' and r ->> 'message' like 'We received a payment, but it is less%', 'short: ' || r::text;
  assert (select count(*) = 1 from bookings where hotel_id = h), 'nothing was booked for the short payment';

  -- 3) the room was taken while the guest paid: not booked, the guest is told, staff get the not-entered alert
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, check_in, check_out, rooms, amount, expires_at)
  values ('watest-wa-cccccccccc', h, '2348030000003', '999', 'Chi N', t + 9, t + 10, '[{"id":"1","qty":2}]', 61500, now() + interval '30 minutes');
  for k in select generate_series(1, 1) loop
    insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, nightly_rate)
    values (h, (select id from guests where hotel_id = h limit 1), 'Studio', t + 9, t + 10, 'phone', 30000);
  end loop;
  r := wa_order_complete(h, 'watest-wa-cccccccccc', 61500);
  assert not (r ->> 'booked')::boolean and r ->> 'reason' = 'sold_out', 'sold out: ' || r::text;
  assert r ->> 'message' like 'We received your payment, but the room is no longer available%', 'guest told: ' || (r ->> 'message');
  assert r ->> 'alert' like 'WHATSAPP BOOKING NOT ENTERED (not enough rooms free)%', 'staff alert: ' || (r ->> 'alert');
  assert (select status = 'failed' and reason = 'sold_out' from whatsapp_orders where ref = 'watest-wa-cccccccccc'), 'order marked failed';

  -- 4) a payment that arrives after the 30 minutes is still booked if the rooms are free; an unpaid link just expires
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, check_in, check_out, rooms, amount, status, expires_at)
  values ('watest-wa-dddddddddd', h, '2348030000004', '999', 'Dayo L', t + 12, t + 13, '[{"id":"1","qty":1}]', 30750, 'expired', now() - interval '2 hours');
  assert (wa_order_complete(h, 'watest-wa-dddddddddd', 30750) ->> 'booked')::boolean, 'a late payment is booked';

  raise exception 'ALL OK';
end $$;
