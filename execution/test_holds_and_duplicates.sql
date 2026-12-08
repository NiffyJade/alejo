-- Test for sql/043_holds_and_duplicates.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/043_holds_and_duplicates.sql execution/test_holds_and_duplicates.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; ci date; co date; q text; denied boolean;
  free_now int;
begin
  insert into hotels (id, slug, name) values (h, 'hold-test', 'Hold Test');
  t := (now() at time zone hotel_tz(h))::date;
  ci := t + 5; co := t + 7;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Suite', 2, 100000), (h, 'Standard', 2, 40000);
  insert into web_channels (hotel_id, room_map) values (h, '{"1": {"type": "Suite"}, "2": {"type": "Standard"}}');

  -- a website guest holds one Suite
  assert (web_check(h, 'tab-a', 'visitor-a', ci, co, '[{"id":"1","qty":1}]', true, '0803 000 0001', 20)->>'held')::boolean, 'held';
  assert (select available_rooms from room_availability(h, ci, co, 'Suite')) = 1, 'Telegram and phone are offered one fewer';
  assert (select available_rooms from room_availability(h, ci, co, 'Standard')) = 2, 'another room type is not touched';
  assert (select available_rooms from room_availability(h, co, co + 1, 'Suite')) = 2, 'nor the nights after';
  assert (select available_rooms from room_availability(h, ci - 1, ci + 1, 'Suite')) = 1, 'a stay that overlaps one night is';
  assert rooms_free(h, 'Suite', ci, co) = 2, 'the front desk still sees every room that is really free';

  r := telegram_book_room(h, 5001, 'Tg One', '+2348050000001', false, 'Suite', ci, co);
  assert (r->>'ok')::boolean, 'the room nobody holds can be booked: ' || r::text;
  r := telegram_book_room(h, 5002, 'Tg Two', '+2348050000002', false, 'Suite', ci, co);
  assert r->>'reason' = 'sold_out', 'the held one cannot, on Telegram: ' || r::text;
  r := telegram_book_room(h, 5003, 'No Phone', null, false, 'Suite', ci, co);
  assert r->>'reason' = 'sold_out', 'nor without a phone number: ' || r::text;
  r := phone_book_room(h, 'Caller', '08050000003', null, 'Suite', ci, co);
  assert r->>'reason' = 'sold_out', 'nor by phone: ' || r::text;
  assert (select count(*) from bookings where hotel_id = h) = 1, 'one booking so far';

  -- the holder themselves is never blocked by their own hold (here, giving up on the website and ringing instead)
  r := phone_book_room(h, 'Holder', '+234 803 000 0001', null, 'Suite', ci, co);
  assert (r->>'ok')::boolean, 'own hold: ' || r::text;
  delete from bookings where hotel_id = h and source = 'phone';
  r := telegram_book_room(h, 5004, 'Holder', '+2348030000001', false, 'Suite', ci, co);
  assert (r->>'ok')::boolean, 'own hold on Telegram: ' || r::text;
  delete from bookings where id = (r->>'booking_id')::uuid;

  -- a hold that has run out counts for nothing
  update web_holds set expires_at = now() - interval '1 second' where hotel_id = h;
  assert (select available_rooms from room_availability(h, ci, co, 'Suite')) = 1, 'expired';
  r := telegram_book_room(h, 5002, 'Tg Two', '+2348050000002', false, 'Suite', ci, co);
  assert (r->>'ok')::boolean, 'booked once the hold ran out: ' || r::text;

  -- a hold given without a phone number still counts
  delete from bookings where hotel_id = h;
  assert (web_check(h, 'tab-b', 'visitor-b', ci, co, '[{"id":"1","qty":2}]', true, null, 20)->>'held')::boolean, 'held without a phone';
  assert phone_book_room(h, 'Caller', '08050000003', null, 'Suite', ci, co)->>'reason' = 'sold_out', 'still blocks';
  delete from web_holds where hotel_id = h;

  -- possible duplicates
  r := website_book(h, 'W-1', 'Ada Obi', '08030000007', null, ci, co, '[{"id":"2","qty":1}]', 'bank_transfer');
  assert (r->>'booked')::boolean and r->>'alert' not like '%DUPLICATE%', 'the first is not a duplicate: ' || (r->>'alert');
  r := website_book(h, 'W-2', 'Ada Obi', '+234 803 000 0007', null, ci + 1, co + 1, '[{"id":"2","qty":1}]', 'bank_transfer');
  assert (r->>'booked')::boolean and r->>'alert' like 'POSSIBLE DUPLICATE: this phone number already has a booking for these nights (% Standard). Check with the guest. Website booking: %',
         'sent twice: ' || (r->>'alert');
  select question into q from escalations where hotel_id = h and id = (r->>'escalation_id')::uuid;
  assert q like 'POSSIBLE DUPLICATE%', 'the Inbox says it too';
  r := website_book(h, 'W-3', 'Ada Obi', '08030000007', null, ci, co, '[{"id":"2","qty":1}]', 'bank_transfer');
  assert not (r->>'booked')::boolean and r->>'alert' like 'POSSIBLE DUPLICATE%WEBSITE BOOKING NOT ENTERED (not enough rooms free)%', 'and when it cannot be entered: ' || (r->>'alert');
  r := website_book(h, 'W-4', 'Ada Obi', '08030000007', null, co + 5, co + 6, '[{"id":"2","qty":1}]', 'bank_transfer');
  assert r->>'alert' not like '%DUPLICATE%', 'other nights are a new booking';
  update bookings set status = 'cancelled', cancelled_at = now() where hotel_id = h;
  r := website_book(h, 'W-5', 'Ada Obi', '08030000007', null, ci, co, '[{"id":"2","qty":1}]', 'bank_transfer');
  assert r->>'alert' not like '%DUPLICATE%', 'cancelled bookings do not count';
  r := website_book(h, 'W-6', 'Someone Else', '08030000008', null, ci, co, '[{"id":"2","qty":1}]', 'bank_transfer');
  assert r->>'alert' not like '%DUPLICATE%', 'another phone is another guest';

  -- permissions are as before
  set local role service_role;
  assert (select count(*) from room_availability(h, ci, co)) = 2 and rooms_free_unheld(h, 'Suite', ci, co) = 2, 'the bot and phone can use them';
  reset role;
  set local role authenticated;
  denied := false;
  begin perform rooms_free_unheld(h, 'Suite', ci, co); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a staff login cannot call it';
  denied := false;
  begin perform website_book(h, 'Z', 'Z', '08030000009', null, ci, co, '[]', 'x'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'website_book stays closed to logins';
  reset role;

  raise exception 'ALL OK';
end
$$;
