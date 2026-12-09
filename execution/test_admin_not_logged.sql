-- Test for sql/049_admin_not_logged.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/049_admin_not_logged.sql execution/test_admin_not_logged.sql
-- A PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; b1 uuid; b2 uuid; n int; before_n int;
begin
  insert into hotels (id, slug, name) values (h, 'adm-test', 'Admin Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 5, 30000);
  insert into staff_users (hotel_id, email, name, role) values (h, 'adm.manager@test.invalid', 'Tunde', 'manager');
  insert into platform_admins (email) values ('adm.boss@test.invalid');
  delete from activity_log where hotel_id = h;

  set local role authenticated;
  -- the platform admin works in the hotel: bookings, payment, discount, check-in, a block, a setting, a room type, a sign-in
  perform set_config('request.jwt.claims', json_build_object('email', 'adm.boss@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_booking(h, 'Ngozi Eze', '08031230000', 'Standard', t + 1, t + 3, 'walk-in', null, false, 0, null, null, 10, 'regular');
  b1 := (r->>'booking_id')::uuid;
  assert b1 is not null, 'the admin can still work: ' || r::text;
  perform staff_record_payment(b1, 20000, 'cash');
  perform staff_set_discount(b1, 15, 'asked nicely');
  perform staff_set_status(b1, 'checkin');
  perform staff_add_block(h, 'Standard', 1, t + 8, t + 9, 'repairs');
  insert into hotel_settings (hotel_id, key, value) values (h, 'CHECKOUT_TIME', '11:00 AM');
  perform manager_save_room_type(h, 'Standard', 'Standard', 5, 35000);
  perform note_signin(h);
  reset role;
  select count(*) into n from activity_log where hotel_id = h;
  assert n = 0, 'nothing the admin did is logged, found ' || n;
  assert exists (select 1 from bookings where id = b1 and discount_percent = 15 and status = 'checked_in'), 'and the work itself happened';

  -- a manager in the same hotel is still logged, and sees no trace of the admin
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'adm.manager@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_booking(h, 'Bola Ade', null, 'Standard', t + 5, t + 6, 'phone');
  b2 := (r->>'booking_id')::uuid;
  perform staff_cancel_booking(b2, 'guest changed plans');
  perform note_signin(h);
  r := activity_feed(h, now() - interval '1 hour', now() + interval '1 hour');
  assert exists (select 1 from jsonb_array_elements(r) x where x->>'action' = 'booking_created' and x->>'actor' = 'adm.manager@test.invalid'), 'the manager is logged: ' || r::text;
  assert exists (select 1 from jsonb_array_elements(r) x where x->>'action' = 'booking_cancelled'), 'the cancellation is logged';
  assert exists (select 1 from jsonb_array_elements(r) x where x->>'action' = 'signed_in' and x->>'actor' = 'adm.manager@test.invalid'), 'the manager sign-in is logged';
  assert not r::text like '%adm.boss%', 'no trace of the admin in the feed';
  reset role;

  -- automatic work (no login) is still logged as automatic
  perform set_config('request.jwt.claims', '', true);
  insert into guests (hotel_id, name) values (h, 'Chi Obi');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source)
    select h, id, 'Standard', t + 10, t + 11, 'telegram' from guests where hotel_id = h and name = 'Chi Obi';
  assert (select count(*) from activity_log where hotel_id = h and actor is null and action = 'booking_created') = 1, 'the bot''s booking is still logged';
  raise exception 'ALL OK';
end $$;
