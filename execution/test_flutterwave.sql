-- Test for sql/048_flutterwave_webhook.sql and sql/078_flw_overpaid_alert.sql. Dry run with the migrations (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/048_flutterwave_webhook.sql sql/078_flw_overpaid_alert.sql execution/test_flutterwave.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; denied boolean; hh text := 'test-hash-' || gen_random_uuid(); wanted jsonb; n int;
begin
  insert into hotels (id, slug, name) values (h, 'flwtest', 'Flw Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 6, 30000);
  insert into web_channels (hotel_id, origins, room_map, flw_hash) values (h, array['https://example.com'], '{"1":{"type":"Studio","rate":30750,"name":"Studio"}}', hh);
  wanted := '[{"id":"1","qty":"2"}]';

  -- staff cannot call any of it
  set local role authenticated;
  denied := false; begin perform flw_receive(hh, '1', 'flwtest-a', 100, 'NGN', 'successful'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'only the webhook function may report money';
  denied := false; begin perform count(*) from flw_payments; exception when insufficient_privilege then denied := true; end;
  assert denied, 'the table is private';
  reset role;

  assert flw_receive('wrong', '1', 'flwtest-a', 100, 'NGN', 'successful') ->> 'reason' = 'hash', 'a wrong hash is refused';
  assert flw_receive('', '1', 'flwtest-a', 100, 'NGN', 'successful') ->> 'reason' = 'hash', 'an empty hash is refused';
  assert (flw_receive(hh, '1', 'flwtest-a', 100, 'NGN', 'failed') ->> 'ignored')::boolean, 'a failed charge is ignored';
  assert (flw_receive(hh, '1', 'paylink-xyz', 100, 'NGN', 'successful') ->> 'ignored')::boolean, 'money from elsewhere is ignored';
  r := flw_receive(hh, '1', 'flwtest-a', 100, 'GHS', 'successful');
  assert (r ->> 'ignored')::boolean and r ->> 'alert' like '%GHS%', 'another currency is flagged: ' || r::text;
  assert not exists (select 1 from flw_payments where hotel_id = h), 'nothing was kept';

  -- 1) booking first, payment second: recorded at once, over both rooms
  r := website_book(h, 'flwtest-one', 'Ada Obi', '08030000001', null, t + 1, t + 3, wanted, 'flutterwave');
  assert (r ->> 'booked')::boolean, 'booked: ' || r::text;
  r := flw_receive(hh, '501', 'flwtest-one', 123000, 'NGN', 'successful', 'Ada Obi', '08030000001');
  assert r ->> 'state' = 'recorded' and r ->> 'alert' like '%123,000%Paid in full.', 'recorded: ' || r::text;
  assert (select count(*) = 2 and sum(amount) = 123000 and bool_and(method = 'flutterwave' and recorded_by = 'Flutterwave')
            from booking_payments p join bookings b on b.id = p.booking_id where b.hotel_id = h and b.web_ref = 'flwtest-one'), 'on both rooms';
  assert (select question like '%UPDATE: Flutterwave confirmed%' from escalations where hotel_id = h and question like '%flwtest-one%'), 'the Inbox item is updated';
  assert flw_status(h, 'flwtest-one') = 123000, 'status';
  assert (flw_receive(hh, '501', 'flwtest-one', 123000, 'NGN', 'successful') ->> 'duplicate')::boolean, 'a repeat changes nothing';
  assert (select sum(amount) = 123000 from booking_payments where hotel_id = h), 'still once';

  -- 2) payment first, booking second: picked up as the booking arrives
  r := flw_receive(hh, '502', 'flwtest-two', 61500, 'NGN', 'successful', 'Bola', '08030000002');
  assert r ->> 'state' = 'waiting' and r ->> 'alert' is null, 'waiting quietly: ' || r::text;
  r := website_book(h, 'flwtest-two', 'Bola Ade', '08030000002', null, t + 1, t + 2, wanted, 'flutterwave');
  assert (r ->> 'booked')::boolean, 'booked: ' || r::text;
  assert flw_status(h, 'flwtest-two') = 61500, 'recorded when the booking came';
  assert (select state = 'recorded' from flw_payments where hotel_id = h and tx_id = '502'), 'marked';
  r := flw_follow_up(h, '502');
  assert r ->> 'alert' is null, 'nothing to chase: ' || r::text;

  -- 3) paid, but the booking never arrives: one Inbox item, once
  perform flw_receive(hh, '503', 'flwtest-three', 30750, 'NGN', 'successful', 'Chi Eze', '08030000003');
  r := flw_follow_up(h, '503');
  assert r ->> 'alert' like 'PAID BUT NOT BOOKED%Chi Eze%08030000003%', 'chased: ' || r::text;
  r := flw_follow_up(h, '503');
  assert r ->> 'alert' is null, 'only once';
  select count(*) into n from escalations where hotel_id = h and question like 'PAID BUT NOT BOOKED%';
  assert n = 1, 'one item';
  r := website_book(h, 'flwtest-three', 'Chi Eze', '08030000003', null, t + 5, t + 6, '[{"id":"1","qty":"1"}]', 'flutterwave');
  assert flw_status(h, 'flwtest-three') = 30750, 'a very late booking still gets its money';

  -- 4) staff typed it in before Flutterwave's message came: not counted twice
  r := website_book(h, 'flwtest-four', 'Dayo Oni', '08030000004', null, t + 8, t + 9, '[{"id":"1","qty":"1"}]', 'flutterwave');
  insert into booking_payments (hotel_id, booking_id, amount, method, recorded_by)
  select h, id, 30750, 'flutterwave', 'desk@test.invalid' from bookings where hotel_id = h and web_ref = 'flwtest-four';
  r := flw_receive(hh, '504', 'flwtest-four', 30750, 'NGN', 'successful');
  assert r ->> 'state' = 'already' and r ->> 'alert' is null, 'already there: ' || r::text;
  assert (select sum(p.amount) = 30750 from booking_payments p join bookings b on b.id = p.booking_id where b.hotel_id = h and b.web_ref = 'flwtest-four'), 'once';

  -- 5) a part payment shows what is left
  r := website_book(h, 'flwtest-five', 'Efe Udo', '08030000005', null, t + 10, t + 12, '[{"id":"1","qty":"1"}]', 'flutterwave');
  r := flw_receive(hh, '505', 'flwtest-five', 1000, 'NGN', 'successful');
  assert r ->> 'alert' like '%Still to pay%60,500%', 'balance: ' || r::text;

  -- 6) paid twice (two different Flutterwave payments for one stay): the second says OVERPAID and leaves an Inbox item to refund it
  r := website_book(h, 'flwtest-six', 'Gina Okoro', '08030000006', null, t + 14, t + 15, '[{"id":"1","qty":"1"}]', 'flutterwave');
  r := flw_receive(hh, '601', 'flwtest-six', 30750, 'NGN', 'successful', 'Gina Okoro', '08030000006');
  assert r ->> 'alert' like '%Paid in full.' and (r ->> 'over')::numeric = 0, 'the first payment is simply paid in full: ' || r::text;
  r := flw_receive(hh, '602', 'flwtest-six', 30750, 'NGN', 'successful', 'Gina Okoro', '08030000006');
  assert (r ->> 'over')::numeric = 30750 and r ->> 'alert' like '%OVERPAID by%30,750%Refund%' and r ->> 'alert' not like '%Paid in full%', 'overpaid: ' || r::text;
  select count(*) into n from escalations where hotel_id = h and question like 'OVERPAID:%flwtest-six%';
  assert n = 1, 'one refund item';
  r := flw_receive(hh, '602', 'flwtest-six', 30750, 'NGN', 'successful', 'Gina Okoro', '08030000006');
  assert (r ->> 'duplicate')::boolean, 'a repeat of the second payment changes nothing';
  select count(*) into n from escalations where hotel_id = h and question like 'OVERPAID:%flwtest-six%';
  assert n = 1, 'still one refund item';
  -- ... and paying a little too much is flagged too
  r := website_book(h, 'flwtest-seven', 'Hope Eke', '08030000007', null, t + 16, t + 17, '[{"id":"1","qty":"1"}]', 'flutterwave');
  r := flw_receive(hh, '701', 'flwtest-seven', 35750, 'NGN', 'successful');
  assert (r ->> 'over')::numeric = 5000 and r ->> 'alert' like '%OVERPAID by%5,000%', 'five thousand too much: ' || r::text;

  raise exception 'ALL OK';
end $$;
