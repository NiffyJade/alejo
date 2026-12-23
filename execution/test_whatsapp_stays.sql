-- Test for sql/075_whatsapp_stays.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/073_whatsapp.sql sql/074_whatsapp_booking.sql sql/075_whatsapp_stays.sql execution/test_whatsapp_stays.sql
-- Rolled back at the end: a PASS looks like  PASS: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; g1 uuid; g2 uuid; g3 uuid; r jsonb; denied boolean; b1 uuid; b2 uuid; b3 uuid; b4 uuid;
begin
  insert into hotels (id, slug, name) values (h, 'wstest', 'Ws Test'), (h2, 'wstest2', 'Ws Test Two');
  t := (now() at time zone hotel_tz(h))::date;
  insert into guests (hotel_id, name, phone) values (h, 'Ada Obi', '+234 803 111 2222') returning id into g1;
  insert into guests (hotel_id, name, phone) values (h, 'Someone Else', '+2348039999999') returning id into g2;
  insert into guests (hotel_id, name, phone) values (h2, 'Ada Other Hotel', '08031112222') returning id into g3;

  -- private to the webhook function
  set local role authenticated;
  denied := false; begin perform wa_stays(h, '2348031112222', 'list'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'only the webhook function may look at a guest''s stays';
  reset role;

  -- nothing yet, a number that is too short, an unknown number, another action
  assert wa_stays(h, '2348031112222', 'list') ->> 'reason' = 'none', 'no stays yet';
  assert wa_stays(h, '12345', 'list') ->> 'reason' = 'none', 'short number matches nothing';
  assert wa_stays(h, '2348037777777', 'checkin') ->> 'reason' = 'none', 'unknown number';
  assert (wa_stays(h, '2348031112222', 'cancel') ->> 'ok')::boolean = false, 'only list, checkin, checkout';

  -- a stay that arrives in three days, a stay in house, one for someone else, one in the other hotel, a finished one
  insert into bookings (hotel_id, guest_id, room_type, room_number, check_in, check_out, source, status) values (h, g1, 'Studio', null, t + 3, t + 5, 'phone', 'booked') returning id into b1;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, g2, 'Studio', t, t + 1, 'phone', 'booked') returning id into b2;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h2, g3, 'Studio', t, t + 1, 'phone', 'booked') returning id into b3;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, g1, 'Studio', t - 5, t - 3, 'phone', 'checked_out');

  r := wa_stays(h, '2348031112222', 'list');
  assert jsonb_array_length(r -> 'stays') = 1, 'only the guest''s own current stay: ' || r::text;
  assert r -> 'stays' -> 0 ->> 'status' = 'booked' and r -> 'stays' -> 0 ->> 'guest_name' = 'Ada Obi', 'the stay: ' || r::text;
  assert r::text not like '%stay_code%' and r::text not like '%"code"%', 'the list never shows the private code';
  assert wa_stays(h, '08031112222', 'list') -> 'stays' -> 0 ->> 'status' = 'booked', 'a number written the Nigerian way finds the same guest';

  -- too early: nothing changes
  r := wa_stays(h, '2348031112222', 'checkin');
  assert r ->> 'reason' = 'too_early' and r -> 'picked' ->> 'check_in' = (t + 3)::text, 'too early: ' || r::text;
  assert (select status = 'booked' from bookings where id = b1), 'still booked';
  r := wa_stays(h, '2348031112222', 'checkout');
  assert r ->> 'reason' = 'not_checked_in', 'cannot check out before checking in: ' || r::text;

  -- the arrival day comes: checked in, with the private code, once
  update bookings set check_in = t, check_out = t + 2 where id = b1;
  r := wa_stays(h, '2348031112222', 'checkin');
  assert r ->> 'reason' is null and jsonb_array_length(r -> 'picked' -> 'codes') = 1, 'checked in: ' || r::text;
  assert r -> 'picked' -> 'codes' -> 0 ->> 'code' = (select stay_code from bookings where id = b1), 'the guest''s own code';
  assert (select status = 'checked_in' and checked_in_at is not null from bookings where id = b1), 'status moved';
  assert (select status = 'booked' from bookings where id = b2) and (select status = 'booked' from bookings where id = b3), 'nobody else''s booking moved';
  r := wa_stays(h, '2348031112222', 'checkin');
  assert r ->> 'reason' = 'already_in' and jsonb_array_length(r -> 'picked' -> 'codes') = 1, 'checking in twice just shows the code again: ' || r::text;

  -- leaving before the departure day goes to the front desk; nothing changes
  r := wa_stays(h, '2348031112222', 'checkout');
  assert r ->> 'reason' = 'early' and r -> 'picked' ->> 'check_out' = (t + 2)::text, 'early: ' || r::text;
  assert (select status = 'checked_in' and check_out = t + 2 from bookings where id = b1), 'an early check-out is not done here';

  -- on the departure day the guest can check out
  update bookings set check_in = t - 1, check_out = t where id = b1;   -- (the stay now ends today)
  r := wa_stays(h, '2348031112222', 'checkout');
  assert r ->> 'reason' is null and r -> 'picked' ->> 'guest_name' = 'Ada Obi', 'checked out: ' || r::text;
  assert (select status = 'checked_out' and checked_out_at is not null from bookings where id = b1), 'status moved';
  assert wa_stays(h, '2348031112222', 'checkout') ->> 'reason' = 'none', 'nothing left to check out';

  -- two rooms booked together are one stay, move together, and each keeps its own code
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, web_ref) values (h, g1, 'Studio', t, t + 2, 'online', 'booked', 'wstest-wa-aaaaaaaaaa') returning id into b3;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status, web_ref) values (h, g1, 'Studio', t, t + 2, 'online', 'booked', 'wstest-wa-aaaaaaaaaa') returning id into b4;
  r := wa_stays(h, '2348031112222', 'list');
  assert jsonb_array_length(r -> 'stays') = 1 and jsonb_array_length(r -> 'stays' -> 0 -> 'rooms') = 2, 'one stay of two rooms: ' || r::text;
  r := wa_stays(h, '2348031112222', 'checkin');
  assert jsonb_array_length(r -> 'picked' -> 'codes') = 2, 'a code for each room: ' || r::text;
  assert (select count(*) = 2 from bookings where id in (b3, b4) and status = 'checked_in'), 'both rooms checked in';

  raise exception 'ALL OK';
end $$;
