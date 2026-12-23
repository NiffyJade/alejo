-- Test for sql/076_whatsapp_notices.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/076_whatsapp_notices.sql execution/test_whatsapp_notices.sql
-- (061 and 073 to 075 are already live; the runner applies what is listed, then the test, then rolls back.)
-- A PASS looks like  PASS: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; utc_h int; d int; tz12 text; tz23 text;
  gA uuid; gB uuid; gC uuid; gD uuid; gE uuid;
  bA uuid; bA2 uuid; bB uuid; bC uuid; bD uuid; bE uuid; bO uuid; bR uuid; bK uuid; bT uuid; bW uuid; bX uuid; bX2 uuid;
  r jsonb; c jsonb; n int; denied boolean;
begin
  -- a time zone in which it is 12:00 now (every hour limit is then inside its window), and one in which it is 23:00
  utc_h := extract(hour from now() at time zone 'utc')::int;
  d := (12 - utc_h + 24) % 24; if d > 14 then d := d - 24; end if;
  tz12 := case when d = 0 then 'Etc/GMT' when d > 0 then 'Etc/GMT-' || d else 'Etc/GMT+' || (-d) end;
  d := (23 - utc_h + 24) % 24; if d > 14 then d := d - 24; end if;
  tz23 := case when d = 0 then 'Etc/GMT' when d > 0 then 'Etc/GMT-' || d else 'Etc/GMT+' || (-d) end;

  insert into hotels (id, slug, name, timezone) values (h, 'wntest', 'Wn Test', tz12), (h2, 'wntest2', 'Wn Test Two', tz12);
  t := (now() at time zone tz12)::date;
  insert into hotel_settings (hotel_id, key, value) values (h, 'CHECKIN_TIME', '2:00 PM'), (h, 'HOTEL_NAME', 'The Wn Test Hotel');
  insert into whatsapp_numbers (phone_number_id, hotel_id, display_phone, active) values ('wn-test-num', h, '+234 800 000 0000', true);

  -- the phone number as WhatsApp writes it
  assert wa_id_of('08031112222') = '2348031112222' and wa_id_of('+234 803 111 2222') = '2348031112222' and wa_id_of('8031112222') = '2348031112222', 'nigerian forms';
  assert wa_id_of('002348031112222') = '2348031112222' and wa_id_of('+44 7700 900123') = '447700900123', 'international forms';
  assert wa_id_of('12345') is null and wa_id_of('') is null and wa_id_of(null) is null and wa_id_of('01 234 5678') is null, 'not a mobile number';

  insert into guests (hotel_id, name, phone) values (h, 'Ada Obi', '08031112222') returning id into gA;
  insert into guests (hotel_id, name, phone, telegram_chat_id) values (h, 'On Telegram', '08032223333', 123456789) returning id into gB;
  insert into guests (hotel_id, name, phone) values (h, 'No Number', '12345') returning id into gC;
  insert into guests (hotel_id, name, phone) values (h, 'Said Stop', '08034445555') returning id into gD;
  insert into guests (hotel_id, name, phone) values (h, 'Tunde Bakare', '08036667777') returning id into gE;

  -- bookings: a new phone booking for tomorrow; two rooms of one website booking; Telegram-linked guest; no number; opted out; Telegram and Booking.com sources
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gA, 'Studio', t + 1, t + 3, 'phone', 'booked') returning id into bA;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, web_ref) values (h, gE, 'Studio', t + 5, t + 6, 'online', 'booked', 'wntest-web-1') returning id into bW;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, web_ref) values (h, gE, 'Studio', t + 5, t + 6, 'online', 'booked', 'wntest-web-1') returning id into bX;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gB, 'Studio', t + 1, t + 2, 'phone', 'booked') returning id into bB;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gC, 'Studio', t + 1, t + 2, 'phone', 'booked') returning id into bC;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gD, 'Studio', t + 1, t + 2, 'phone', 'booked') returning id into bD;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gE, 'Studio', t + 8, t + 9, 'telegram', 'booked') returning id into bT;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gE, 'Studio', t + 9, t + 10, 'booking.com', 'booked') returning id into bK;
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, check_in, check_out, rooms, amount, status, expires_at)
    values ('wntest-wa-aaaaaaaaaa', h, '2348036667777', 'wn-test-num', 'Tunde', t + 11, t + 12, '[{"id":"1","qty":1}]', 30000, 'booked', now() + interval '1 hour');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, web_ref) values (h, gE, 'Studio', t + 11, t + 12, 'online', 'booked', 'wntest-wa-aaaaaaaaaa') returning id into bO;
  perform wa_opt_out(h, '2348034445555');

  -- switched off: nothing is queued
  assert wa_notices_enqueue() = 0, 'nothing while the number is off';
  update whatsapp_numbers set notices_on = true, notices_from = now() - interval '1 hour' where phone_number_id = 'wn-test-num';

  n := wa_notices_enqueue();
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'confirmed' and wa_id = '2348031112222') = 1, 'Ada is sent a confirmation';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'confirmed' and wa_id = '2348036667777') = 1, 'two rooms of one website booking are one message';
  assert (select count(*) from whatsapp_notices where hotel_id = h) = 2, 'only those two: ' || (select string_agg(kind || ':' || wa_id, ', ') from whatsapp_notices where hotel_id = h);
  assert wa_notices_enqueue() = 0, 'a second run adds nothing';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'reminder') = 0, 'no reminder for a booking made a moment ago: it was just confirmed';

  -- the reminder: a booking made yesterday, arriving tomorrow
  update bookings set created_at = now() - interval '20 hours' where id = bB;
  update guests set telegram_chat_id = null where id = gB;
  update bookings set created_at = now() - interval '20 hours' where id = bA;
  delete from whatsapp_notices where hotel_id = h;
  perform wa_notices_enqueue();
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'reminder' and wa_id in ('2348031112222', '2348032223333')) = 2, 'reminders the day before arrival';
  update guests set telegram_chat_id = 123456789 where id = gB;

  -- checkout day and thank-you
  update whatsapp_numbers set notices_from = now() - interval '2 days' where phone_number_id = 'wn-test-num';
  insert into guests (hotel_id, name, phone) values (h, 'Chi Eze', '08038889999') returning id into gE;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gE, 'Studio', t - 2, t, 'phone', 'checked_in') returning id into bR;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, checked_out_at) values (h, gE, 'Studio', t - 4, t - 1, 'phone', 'checked_out', now() - interval '3 hours') returning id into bE;
  perform wa_notices_enqueue();
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'checkout' and booking_id = bR) = 1, 'checkout day reminder';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'thanks' and booking_id = bE) = 1, 'thank-you after checkout';

  -- the sender: takes the waiting lines with the facts it needs, once
  c := wa_notices_claim(50);
  assert jsonb_array_length(c) >= 4, 'claimed: ' || c::text;
  assert (select count(*) from jsonb_array_elements(c) x where x ->> 'kind' = 'reminder' and x ->> 'hotel_name' = 'The Wn Test Hotel' and x ->> 'checkin_time' = '2:00 PM') = 2, 'hotel name and check-in time come with it';
  assert (select x -> 'stay' ->> 'check_in' from jsonb_array_elements(c) x where x ->> 'kind' = 'reminder' and x ->> 'wa_id' = '2348031112222') = (t + 1)::text, 'the stay';
  assert jsonb_array_length(wa_notices_claim(50)) = 0, 'a line is taken once';
  assert (select tries = 1 from whatsapp_notices where hotel_id = h and kind = 'checkout'), 'tries counted';
  perform wa_notices_finish((select id from whatsapp_notices where hotel_id = h and kind = 'checkout'), 'sent', null, 'wamid.x');
  assert (select checkout_reminder_sent_at is not null from bookings where id = bR), 'a sent checkout reminder marks the stay';
  perform wa_notices_finish((select id from whatsapp_notices where hotel_id = h and kind = 'thanks'), 'retry', 'timeout', null);
  assert (select status = 'waiting' and claimed_at is null from whatsapp_notices where hotel_id = h and kind = 'thanks'), 'a retry is waiting again';
  update whatsapp_notices set tries = 3 where hotel_id = h and kind = 'thanks';
  perform wa_notices_finish((select id from whatsapp_notices where hotel_id = h and kind = 'thanks'), 'retry', 'timeout', null);
  assert (select status = 'failed' from whatsapp_notices where hotel_id = h and kind = 'thanks'), 'three tries and it is dropped';

  -- the quiet hours: nothing is queued at 23:00 hotel time
  delete from whatsapp_notices where hotel_id = h;
  update hotels set timezone = tz23 where id = h;
  update bookings set created_at = now() where id = bA;
  assert wa_notices_enqueue() = 0, 'nothing at night';
  update hotels set timezone = tz12 where id = h;

  -- ratings: only the guest's own number, only after checkout; a low one opens a complaint, once
  r := wa_rate(h, '2348038889999', bE, 2);
  assert (r ->> 'ok')::boolean and (r ->> 'new_item')::boolean, 'low rating opens an item: ' || r::text;
  assert (select rating = 2 from bookings where id = bE), 'stored';
  assert not (wa_rate(h, '2348038889999', bE, 1) ->> 'new_item')::boolean, 'one complaint per stay';
  assert wa_rate(h, '2348031112222', bE, 5) ->> 'reason' = 'not_yours', 'someone else''s number';
  assert wa_rate(h, '2348038889999', bR, 5) ->> 'reason' = 'not_finished', 'not yet checked out';
  assert wa_rate(h2, '2348038889999', bE, 5) ->> 'reason' = 'not_found', 'another hotel';
  assert wa_rate(h, '2348038889999', bE, 9) ->> 'reason' = 'rating', 'out of range';
  assert (wa_rate(h, '2348038889999', bE, 5) ->> 'ok')::boolean and not (wa_rate(h, '2348038889999', bE, 5) ->> 'new_item')::boolean, 'a better rating opens nothing';

  -- the payment confirmation in Pidgin when the guest booked in Pidgin
  insert into web_channels (hotel_id, origins, room_map, flw_hash) values (h, array['https://example.com'], '{"1":{"type":"Studio","rate":30750,"name":"Studio Apartment"}}', 'wn-hash-' || gen_random_uuid());
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 5, 30000);
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, check_in, check_out, rooms, amount, expires_at, lang)
    values ('wntest-wa-bbbbbbbbbb', h, '2348030000001', 'wn-test-num', 'Ada Obi', t + 20, t + 21, '[{"id":"1","qty":1}]', 30750, now() + interval '30 minutes', 'pcm');
  r := wa_order_complete(h, 'wntest-wa-bbbbbbbbbb', 30750);
  assert r ->> 'message' like 'Payment don enter, thank you Ada. Your booking don confirm%We dey wait to welcome you.', 'pidgin: ' || (r ->> 'message');
  insert into whatsapp_orders (ref, hotel_id, wa_id, number_id, name, check_in, check_out, rooms, amount, expires_at)
    values ('wntest-wa-cccccccccc', h, '2348030000002', 'wn-test-num', 'Bayo K', t + 22, t + 23, '[{"id":"1","qty":1}]', 30750, now() + interval '30 minutes');
  assert wa_order_complete(h, 'wntest-wa-cccccccccc', 30750) ->> 'message' like 'Payment received, thank you Bayo.%', 'english still English';

  -- private to the sender
  set local role authenticated;
  denied := false; begin perform wa_notices_claim(1); exception when insufficient_privilege then denied := true; end;
  assert denied, 'only the sender may take lines';
  denied := false; begin perform count(*) from whatsapp_notices; exception when insufficient_privilege then denied := true; end;
  assert denied, 'the queue is private';
  reset role;

  raise exception 'ALL OK';
end $$;
