-- Test for sql/060_guest_confirmation.sql (needs 055 to 059). Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/060_guest_confirmation.sql execution/test_guest_confirmation.sql
do $$
declare
  h uuid := gen_random_uuid(); em text := 'desk-gc@test.invalid'; t date := (now() at time zone 'Africa/Lagos')::date;
  linked uuid := gen_random_uuid(); fresh uuid := gen_random_uuid(); r jsonb; b uuid; ids uuid[]; v jsonb; n int;
  gl int := 0;
begin
  insert into hotels (id, slug, name) values (h, 'gc-a', 'GC Hotel');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'manager', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 10, 20000);
  insert into guests (id, hotel_id, name, phone, telegram_chat_id) values (linked, h, 'Linked Guest', '08031110000', 777000111), (fresh, h, 'New Guest', '08032220000', null);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  -- a walk-in for a guest who is linked: one line for the guest, one for the staff
  r := staff_create_booking(h, 'Linked Guest', '08031110000', 'Studio', t + 1, t + 2, 'walk-in', null, false, 0, null, linked);
  assert r->>'ok' = 'true', 'created: ' || r::text;
  b := (r->>'booking_id')::uuid;
  assert (select count(*) from staff_alerts where booking_id = b and kind = 'guest_booked') = 1, 'the guest line is written';
  assert (select count(*) from staff_alerts where booking_id = b and kind = 'booked') = 1, 'and the staff line too';

  -- the claim hands the edge function the guest''s chat and the hotel''s name
  v := claim_staff_alerts(500);
  assert exists (select 1 from jsonb_array_elements(v) x where x->>'kind' = 'guest_booked' and x->'booking'->>'guest_chat' = '777000111' and x->>'hotel_name' = 'GC Hotel'), 'claim carries the chat and hotel name: ' || v::text;

  -- a guest who is not on Telegram gets nothing
  r := staff_create_booking(h, 'New Guest', '08032220000', 'Studio', t + 1, t + 2, 'walk-in', null, false, 0, null, fresh);
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'guest_booked') = 0, 'not linked: no guest line';

  -- the Telegram bot confirms its own bookings; Booking.com confirms its own
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, linked, 'Studio', t + 3, t + 4, 'telegram') returning id into b;
  assert (select count(*) from staff_alerts where booking_id = b and kind = 'guest_booked') = 0, 'source telegram: none';
  r := staff_create_booking(h, 'Linked Guest', '08031110000', 'Studio', t + 3, t + 4, 'booking.com', null, false, 0, null, linked);
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'guest_booked') = 0, 'source booking.com: none';

  -- checked in at once: yes. Already left: no (nothing to confirm).
  r := staff_create_booking(h, 'Linked Guest', '08031110000', 'Studio', t, t + 1, 'walk-in', null, true, 0, null, linked);
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'guest_booked') = 1, 'checked in at once: a welcome';
  r := staff_create_booking(h, 'Linked Guest', '08031110000', 'Studio', t - 2, t, 'walk-in', null, false, 0, null, linked, 0, null, null, true);
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'guest_booked') = 0, 'already left: none';

  -- several rooms in one booking: a line per room, which the function sends as one message (same group_id)
  r := staff_create_group(h, 'Linked Guest', '08031110000', t + 5, t + 6, '[{"type":"Studio","qty":3}]'::jsonb, 'walk-in', false, 0, null, linked);
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  assert (select count(*) from staff_alerts where booking_id = any(ids) and kind = 'guest_booked') = 3, 'a line per room';
  assert (select count(distinct x->'booking'->>'group_id') from jsonb_array_elements(claim_staff_alerts(500)) x where x->>'kind' = 'guest_booked' and (x->>'booking_id')::uuid = any(ids)) <= 1, 'one group key';

  -- a hotel can switch it off without losing the staff message
  insert into hotel_settings (hotel_id, key, value) values (h, 'GUEST_CONFIRMATION', 'off');
  r := staff_create_booking(h, 'Linked Guest', '08031110000', 'Studio', t + 7, t + 8, 'walk-in', null, false, 0, null, linked);
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'guest_booked') = 0, 'switched off: none';
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'booked') = 1, 'the staff message is still sent';

  -- and the staff message can be off while the guest still hears
  delete from hotel_settings where hotel_id = h and key = 'GUEST_CONFIRMATION';
  insert into hotel_settings (hotel_id, key, value) values (h, 'BOOKING_ALERTS', 'off');
  r := staff_create_booking(h, 'Linked Guest', '08031110000', 'Studio', t + 9, t + 10, 'walk-in', null, false, 0, null, linked);
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'guest_booked') = 1, 'staff alerts off: the guest still hears';
  assert (select count(*) from staff_alerts where booking_id = (r->>'booking_id')::uuid and kind = 'booked') = 0, 'and staff do not';

  -- nobody but the service can read the lines or call the claim
  assert not has_function_privilege('anon', 'claim_staff_alerts(int)', 'execute') and not has_function_privilege('authenticated', 'claim_staff_alerts(int)', 'execute'), 'claim is private';

  raise exception 'ALL OK';
end $$;
