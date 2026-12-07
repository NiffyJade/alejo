-- Test for sql/040_website_channel.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/040_website_channel.sql execution/test_website_channel.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; r2 jsonb; n int; q text; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'web-test', 'Web Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 3, 40000), (h, 'Suite', 1, 100000);
  insert into web_channels (hotel_id, room_map) values (h, '{"1": {"type": "standard", "rate": 41750}, "2": {"type": "Suite"}, "9": {"type": "Gone"}}');

  -- two Standard and one Suite for two nights, by bank transfer
  r := website_book(h, 'BANK-1', '  Ada   Obi ', '0803 000 0001', 'ada@test.invalid', t + 1, t + 3,
                    '[{"id":"1","qty":"2"},{"id":"2","qty":1}]', 'bank_transfer', '3', 'None', 'https://x.test/p.png');
  assert (r->>'ok')::boolean and (r->>'booked')::boolean and jsonb_array_length(r->'bookings') = 3, 'three rooms booked: ' || r::text;
  assert (select count(*) = 3 and bool_and(source = 'online' and status = 'booked') from bookings where hotel_id = h), 'they are online bookings';
  assert (select count(*) from bookings where hotel_id = h and room_type = 'Standard' and nightly_rate = 41750) = 2, 'the website price is used when the map has one';
  assert (select nightly_rate from bookings where hotel_id = h and room_type = 'Suite') = 100000, 'else the room price in Alejo';
  assert (select count(*) from guests where hotel_id = h and name = 'Ada Obi' and phone = '0803 000 0001') = 1, 'one guest, name tidied';
  select question into q from escalations where hotel_id = h;
  assert q like 'Website booking: 2 x Standard, 1 x Suite,%(2 nights), N367,000.%NOT yet confirmed%https://x.test/p.png%BANK-1%' and q not like '%Asked:%', 'the staff note: ' || q;
  assert (select kind = 'request' and category = 'booking' and status = 'open' and booking_id is not null from escalations where hotel_id = h), 'it is an open item in the Inbox';
  assert not exists (select 1 from booking_payments p join bookings b on b.id = p.booking_id where b.hotel_id = h), 'nothing is marked paid';

  -- the same reference again (refresh, retry): nothing new
  r2 := website_book(h, 'BANK-1', 'Ada Obi', '08030000001', null, t + 1, t + 3, '[{"id":"1","qty":1}]', 'bank_transfer');
  assert (r2->>'duplicate')::boolean and (select count(*) from bookings where hotel_id = h) = 3 and (select count(*) from escalations where hotel_id = h) = 1, 'a repeat changes nothing';

  -- no room left: not booked, but staff are told to call, and no half booking is left
  r := website_book(h, 'FLW-2', 'Bola', '08030000002', null, t + 1, t + 2, '[{"id":"1","qty":1},{"id":"2","qty":1}]', 'flutterwave', null, 'late arrival');
  assert (r->>'ok')::boolean and not (r->>'booked')::boolean and r->>'reason' = 'sold_out', 'sold out: ' || r::text;
  assert (select count(*) from bookings where hotel_id = h) = 3, 'nothing was booked, not even the free Standard';
  assert (select question like 'WEBSITE BOOKING NOT ENTERED (not enough rooms free). Call the guest:%Bola, 08030000002%Flutterwave%Asked: late arrival%' from escalations where hotel_id = h and caller_name = 'Bola'), 'staff are told';

  assert website_book(h, 'F3', 'Chi', '08030000003', null, t - 1, t + 2, '[{"id":"1","qty":1}]', 'bank_transfer')->>'reason' = 'dates', 'a past date';
  assert website_book(h, 'F4', 'Chi', '08030000003', null, t + 5, t + 6, '[{"id":"77","qty":1}]', 'bank_transfer')->>'reason' = 'room_type', 'a room we do not know';
  assert website_book(h, 'F5', 'Chi', '08030000003', null, t + 5, t + 6, '[{"id":"9","qty":1}]', 'bank_transfer')->>'reason' = 'room_type', 'a room that is no longer sold';
  assert website_book(h, 'F6', 'Chi', '08030000003', null, t + 5, t + 6, '[{"id":"1","qty":11}]', 'bank_transfer')->>'reason' = 'quantity', 'too many';
  assert website_book(h, 'F7', 'Chi', '08030000003', null, t + 5, t + 6, '[{"id":"1","qty":"x"}]', 'bank_transfer')->>'reason' = 'quantity', 'no rooms';
  assert website_book(h, '', 'Chi', '08030000003', null, t + 5, t + 6, '[]', 'bank_transfer')->>'reason' = 'details', 'no reference';
  assert website_book(h, 'F8', 'Chi', '123', null, t + 5, t + 6, '[]', 'bank_transfer')->>'reason' = 'details', 'no phone';
  assert website_book(gen_random_uuid(), 'F9', 'Chi', '08030000003', null, t + 5, t + 6, '[]', 'x')->>'reason' = 'hotel', 'unknown hotel';

  -- one number cannot hold more than 10 rooms
  update room_types set total_rooms = 50 where hotel_id = h and name = 'Standard';
  assert (website_book(h, 'G1', 'Dayo', '08030000004', null, t + 10, t + 11, '[{"id":"1","qty":8}]', 'bank_transfer')->>'booked')::boolean, '8 rooms';
  assert website_book(h, 'G2', 'Dayo', '+234 803 000 0004', null, t + 12, t + 13, '[{"id":"1","qty":3}]', 'bank_transfer')->>'reason' = 'limit', 'the 11th is refused';

  -- rate limit
  assert web_allow(h, 'chat', 'a', 2, 3, 10) and web_allow(h, 'chat', 'a', 2, 3, 10) and not web_allow(h, 'chat', 'a', 2, 3, 10), 'per visitor';
  assert web_allow(h, 'chat', 'b', 2, 3, 10) and not web_allow(h, 'chat', 'c', 2, 3, 10), 'per hotel';
  assert web_allow(h, 'contact', 'a', 2, 3, 10), 'kinds are counted apart';

  -- visitors and staff logins can do none of this directly
  set local role anon;
  denied := false;
  begin perform website_book(h, 'Z', 'Z', '08030000009', null, t + 1, t + 2, '[]', 'x'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a visitor cannot call website_book';
  denied := false;
  begin select count(*) into n from web_channels; exception when insufficient_privilege then denied := true; end;
  assert denied, 'a visitor cannot read the keys';
  reset role;
  set local role authenticated;
  denied := false;
  begin select count(*) into n from web_bookings; exception when insufficient_privilege then denied := true; end;
  assert denied, 'a staff login cannot read the website payloads';
  denied := false;
  begin perform web_allow(h, 'chat', 'z', 1, 1, 1); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a staff login cannot use up the rate limit';
  reset role;

  -- and the service role, which the edge function uses, can
  set local role service_role;
  assert (website_book(h, 'S1', 'Efe', '08030000005', null, t + 20, t + 21, '[{"id":"1","qty":1}]', 'bank_transfer')->>'booked')::boolean, 'service role books';
  assert web_allow(h, 'booking', 'srv', 5, 50, 10), 'service role counts';
  reset role;

  -- ---- holds: two website guests and the last Suite (one Suite, nights t+25 to t+28)
  set local role service_role;
  r := web_check(h, 'tab-a', 'ip-a', t + 25, t + 27, '[{"id":"2","qty":1}]');
  assert (r->>'ok')::boolean and r->'full' = '[]' and not (r->>'held')::boolean, 'free, and only looking holds nothing: ' || r::text;
  r := web_check(h, 'tab-a', 'ip-a', t + 25, t + 27, '[{"id":"2","qty":1}]', true, '0803 000 0007', 20);
  assert (r->>'held')::boolean, 'held for the one who is paying';
  r := web_check(h, 'tab-b', 'ip-b', t + 26, t + 28, '[{"id":"2","qty":1}]', true, '08030000008');
  assert r->'full'->0->>'free' = '0' and not (r->>'held')::boolean, 'the next guest is told it is full: ' || r::text;
  assert web_check(h, 'tab-b', 'ip-b', t + 27, t + 28, '[{"id":"2","qty":1}]')->'full' = '[]', 'the night after the first guest leaves is free';
  assert web_check(h, 'tab-a', 'ip-a', t + 25, t + 27, '[{"id":"2","qty":1}]', true, '08030000007')->'full' = '[]', 'a guest is not blocked by their own hold';
  -- the front desk and the other channels are not blocked by a hold
  assert rooms_free(h, 'Suite', t + 25, t + 27) = 1, 'a hold does not change the real count';
  -- changing the choice lets the room go
  perform web_check(h, 'tab-a', 'ip-a', t + 25, t + 27, '[{"id":"1","qty":1}]');
  assert web_check(h, 'tab-b', 'ip-b', t + 25, t + 27, '[{"id":"2","qty":1}]')->'full' = '[]', 'released';
  -- the booking that follows releases the hold, matched by phone
  perform web_check(h, 'tab-a', 'ip-a', t + 25, t + 27, '[{"id":"2","qty":1}]', true, '+234 803 000 0007');
  assert (website_book(h, 'H1', 'Gbenga', '08030000007', null, t + 25, t + 27, '[{"id":"2","qty":1}]', 'bank_transfer')->>'booked')::boolean, 'the holder books';
  reset role;
  assert not exists (select 1 from web_holds where hotel_id = h), 'the hold is gone once booked';
  -- an expired hold counts for nothing
  insert into web_holds (hotel_id, token, who, room_type, qty, check_in, check_out, expires_at) values (h, 'old', 'ip-x', 'Suite', 1, t + 29, t + 30, now() - interval '1 minute');
  assert web_check(h, 'tab-c', 'ip-c', t + 29, t + 30, '[{"id":"2","qty":1}]')->'full' = '[]', 'expired';
  -- one visitor cannot hold the hotel
  perform web_check(h, 'x1', 'ip-z', t + 5, t + 6, '[{"id":"1","qty":1}]', true);
  perform web_check(h, 'x2', 'ip-z', t + 5, t + 6, '[{"id":"1","qty":1}]', true);
  perform web_check(h, 'x3', 'ip-z', t + 5, t + 6, '[{"id":"1","qty":1}]', true);
  assert not (web_check(h, 'x4', 'ip-z', t + 5, t + 6, '[{"id":"1","qty":1}]', true)->>'held')::boolean, 'a fourth hold from one address is not made';
  assert not (web_check(h, 'x5', 'ip-y', t + 5, t + 6, '[{"id":"1","qty":11}]', true)->>'held')::boolean, 'more than 10 rooms is never held';
  perform web_check(h, 'y1', 'ip-y', t + 5, t + 6, '[{"id":"1","qty":10}]', true);
  assert not (web_check(h, 'w1', 'ip-w', t + 5, t + 6, '[{"id":"1","qty":8}]', true)->>'held')::boolean, 'no more than 20 rooms held across the hotel';
  -- rooms kept back from the website
  delete from web_holds where hotel_id = h;
  update web_channels set room_map = jsonb_set(room_map, '{2,keep}', '1') where hotel_id = h;
  assert web_check(h, 'k', 'ip-k', t + 40, t + 41, '[{"id":"2","qty":1}]')->'full'->0->>'free' = '0', 'a kept-back room is not offered online';
  assert web_check(h, 'k', 'ip-k', t - 2, t - 1, '[{"id":"2","qty":1}]')->'full' = '[]', 'past dates are left to the site';
  -- the chat's list agrees with the form: kept-back and held rooms are not offered, except to the one holding
  assert (select available_rooms from web_availability(h, t + 40, t + 41) where room_type = 'Suite') = 0, 'chat: kept back';
  update web_channels set room_map = room_map #- '{2,keep}' where hotel_id = h;
  assert (select available_rooms from web_availability(h, t + 40, t + 41) where room_type = 'Suite') = 1, 'chat: free';
  perform web_check(h, 'mine', 'ip-m', t + 40, t + 41, '[{"id":"2","qty":1}]', true);
  assert (select available_rooms from web_availability(h, t + 40, t + 41, 'other') where room_type = 'Suite') = 0, 'chat: held by someone else';
  assert (select available_rooms from web_availability(h, t + 40, t + 41, 'mine') where room_type = 'Suite') = 1, 'chat: my own hold does not hide it from me';
  set local role anon;
  denied := false;
  begin perform web_check(h, 'a', 'a', t + 1, t + 2, '[]'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a visitor cannot call web_check directly';
  reset role;

  raise exception 'ALL OK';
end $$;
