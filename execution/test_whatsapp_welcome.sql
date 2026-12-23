-- Test for sql/079_whatsapp_walkin_welcome.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/076_whatsapp_notices.sql sql/079_whatsapp_walkin_welcome.sql execution/test_whatsapp_welcome.sql
-- A PASS looks like  PASS: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; t2 date; utc_h int; d int; tz12 text; tz23 text;
  gA uuid; gB uuid; gC uuid; gD uuid; gE uuid; gF uuid; gG uuid; gH uuid;
  bA uuid; bB uuid; bE uuid; bF uuid; bG uuid; bH uuid; bW uuid; c jsonb; n int;
begin
  utc_h := extract(hour from now() at time zone 'utc')::int;
  d := (12 - utc_h + 24) % 24; if d > 14 then d := d - 24; end if;
  tz12 := case when d = 0 then 'Etc/GMT' when d > 0 then 'Etc/GMT-' || d else 'Etc/GMT+' || (-d) end;
  d := (23 - utc_h + 24) % 24; if d > 14 then d := d - 24; end if;
  tz23 := case when d = 0 then 'Etc/GMT' when d > 0 then 'Etc/GMT-' || d else 'Etc/GMT+' || (-d) end;
  insert into hotels (id, slug, name, timezone) values (h, 'wwtest', 'Ww Test', tz12), (h2, 'wwtest2', 'Ww Test Two', tz23);
  t := (now() at time zone tz12)::date; t2 := (now() at time zone tz23)::date;
  insert into whatsapp_numbers (phone_number_id, hotel_id, display_phone, active, notices_on, notices_from) values
    ('ww-test-1', h, '+234 800 000 0001', true, true, now() - interval '1 hour'), ('ww-test-2', h2, '+234 800 000 0002', true, true, now() - interval '1 hour');

  insert into guests (hotel_id, name, phone) values (h, 'Ada Obi', '08031112222') returning id into gA;                       -- walk-in, checked in now
  insert into guests (hotel_id, name, phone) values (h, 'Bola Ade', '08032223333') returning id into gB;                      -- walk-in, booked for today, not yet in
  insert into guests (hotel_id, name, phone) values (h, 'No Phone', null) returning id into gC;
  insert into guests (hotel_id, name, phone, telegram_chat_id) values (h, 'On Telegram', '08034445555', 123456789) returning id into gD;
  insert into guests (hotel_id, name, phone) values (h, 'Said Stop', '08036667777') returning id into gE;
  insert into guests (hotel_id, name, phone) values (h, 'Old Stay', '08037778888') returning id into gF;                       -- walk-in from two days ago, still in
  insert into guests (hotel_id, name, phone) values (h, 'Later Walkin', '08038889999') returning id into gG;                   -- desk booking for next week
  insert into guests (hotel_id, name, phone) values (h2, 'Night Arrival', '08039990000') returning id into gH;                 -- walk-in at 23:00

  insert into bookings (hotel_id, guest_id, room_type, room_number, check_in, check_out, source, status, checked_in_at) values (h, gA, 'Studio', '12', t, t + 2, 'walk-in', 'checked_in', now()) returning id into bA;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gB, 'Studio', t, t + 1, 'walk-in', 'booked') returning id into bB;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gC, 'Studio', t, t + 1, 'walk-in', 'booked');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gD, 'Studio', t, t + 1, 'walk-in', 'booked');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gE, 'Studio', t, t + 1, 'walk-in', 'booked');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, created_at, checked_in_at) values (h, gF, 'Studio', t - 2, t + 2, 'walk-in', 'checked_in', now() - interval '2 days', now() - interval '2 days') returning id into bF;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, gG, 'Studio', t + 7, t + 8, 'walk-in', 'booked') returning id into bG;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, checked_in_at) values (h2, gH, 'Studio', t2, t2 + 1, 'walk-in', 'checked_in', now()) returning id into bH;
  -- a guest of the website: no welcome, the usual confirmation
  insert into guests (hotel_id, name, phone) values (h, 'Web Guest', '08031230000') returning id into gA;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, web_ref) values (h, gA, 'Studio', t + 3, t + 4, 'online', 'booked', 'wwtest-web') returning id into bW;
  perform wa_opt_out(h, '2348036667777');

  n := wa_notices_enqueue();
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'welcome' and wa_id = '2348031112222') = 1, 'checked-in walk-in is welcomed';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'welcome' and wa_id = '2348032223333') = 1, 'walk-in booked for today is welcomed';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'confirmed' and wa_id in ('2348031112222', '2348032223333')) = 0, 'and not also told "booking confirmed"';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'welcome') = 2, 'only those two (no phone, Telegram, STOP, two days ago): '
    || (select string_agg(kind || ':' || wa_id, ', ') from whatsapp_notices where hotel_id = h);
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'confirmed' and wa_id = '2348038889999') = 1, 'a desk booking for next week is still confirmed';
  assert (select count(*) from whatsapp_notices where hotel_id = h and kind = 'confirmed' and wa_id = '2348031230000') = 1, 'the website booking is confirmed as before';
  assert (select count(*) from whatsapp_notices where hotel_id = h2 and kind = 'welcome') = 1, 'welcomed at 23:00 too (no quiet hours for a guest at the desk)';
  assert wa_notices_enqueue() = 0, 'a second run adds nothing';

  c := wa_notices_claim(50);
  assert (select count(*) from jsonb_array_elements(c) e where e ->> 'kind' = 'welcome' and e -> 'stay' -> 'statuses' ? 'checked_in') >= 1, 'the line carries the stay: ' || c::text;
  assert (select e -> 'stay' -> 'rooms' -> 0 ->> 'room_number' from jsonb_array_elements(c) e where e ->> 'kind' = 'welcome' and e ->> 'wa_id' = '2348031112222') = '12', 'with the room number';
  perform wa_notices_finish(id, 'sent') from whatsapp_notices where kind = 'welcome' and hotel_id = h;
  assert (select count(*) from whatsapp_notices where kind = 'welcome' and hotel_id = h and status = 'sent') = 2, 'marked sent';
  assert (select reminder_sent_at is null and thanks_sent_at is null and checkout_reminder_sent_at is null from bookings where id = bA), 'a welcome marks none of the stay''s other messages';
  assert wa_notices_enqueue() = 0, 'and is never queued again';

  -- the number is switched on after the walk-in was made: not welcomed
  update whatsapp_numbers set notices_from = now() + interval '1 hour' where phone_number_id = 'ww-test-2';
  insert into guests (hotel_id, name, phone) values (h2, 'Too Early', '08030001111') returning id into gH;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, checked_in_at) values (h2, gH, 'Studio', t2, t2 + 1, 'walk-in', 'checked_in', now());
  assert wa_notices_enqueue() = 0, 'nothing from before the number was switched on';

  raise exception 'ALL OK';
end $$;
