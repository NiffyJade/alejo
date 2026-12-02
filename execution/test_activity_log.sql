-- Test for sql/038_activity_log.sql. Before 038 is applied, as a DRY RUN with 036 and 038:
--   python -I -X utf8 execution/dry_run_sql.py sql/036_discounts.sql sql/037_guest_profiles.sql sql/038_activity_log.sql execution/test_activity_log.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; g uuid; r jsonb; b1 uuid; b2 uuid; bot uuid; ok boolean; n int;
  who text; feed jsonb;
begin
  insert into hotels (id, slug, name) values (h, 'act-test', 'Activity Test'), (h2, 'act-other', 'Other');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 5, 30000), (h2, 'Standard', 5, 1);
  insert into staff_users (hotel_id, email, name, role) values
    (h, 'act.staff@test.invalid', 'Amaka', 'staff'), (h, 'act.manager@test.invalid', 'Tunde', 'manager'), (h2, 'act.other@test.invalid', 'Zed', 'manager');
  delete from activity_log where hotel_id = h;                           -- the two staff rows above are not part of the story

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'act.staff@test.invalid', 'role', 'authenticated')::text, true);
  -- front desk makes a booking with 10% off, takes a part payment, changes the discount, and checks the guest in a day early
  r := staff_create_booking(h, 'Ngozi Eze', '08031230000', 'Standard', t + 1, t + 3, 'walk-in', null, false, 0, null, null, 10, 'regular');
  b1 := (r->>'booking_id')::uuid;
  perform staff_record_payment(b1, 20000, 'cash');
  perform staff_set_discount(b1, 15, 'asked nicely');
  perform staff_set_status(b1, 'checkin');
  perform note_signin(h); perform note_signin(h);

  -- the manager cancels another booking, blocks a room, changes a setting and a room type
  perform set_config('request.jwt.claims', json_build_object('email', 'act.manager@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_booking(h, 'Bola Ade', null, 'Standard', t + 5, t + 6, 'phone');
  b2 := (r->>'booking_id')::uuid;
  perform staff_cancel_booking(b2, 'guest changed plans');
  perform staff_add_block(h, 'Standard', 1, t + 8, t + 9, 'repairs');
  insert into hotel_settings (hotel_id, key, value) values (h, 'CHECKOUT_TIME', '11:00 AM'), (h, 'WIFI_PASSWORD', 'topsecret123');
  perform manager_save_room_type(h, 'Standard', 'Standard', 5, 35000);

  -- reading as the manager
  feed := activity_feed(h, now() - interval '1 hour', now() + interval '1 hour');
  select string_agg(x->>'action', ',' order by (x->>'id')::bigint) into who from jsonb_array_elements(feed) x;
  assert who like '%booking_created%payment%discount_changed%dates_changed%checked_in%', 'actions recorded in order: ' || who;
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'action' = 'booking_created' and x->>'actor' = 'act.staff@test.invalid' and x->>'actor_name' = 'Amaka'
                   and x->>'summary' like 'Booked Standard for Ngozi Eze%2 nights%10% discount%walk-in%'), 'who booked it, and what: ' || feed::text;
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'action' = 'payment' and x->>'summary' like 'Recorded a payment of ₦20,000 (cash) for Ngozi Eze%'), 'payment sentence';
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'action' = 'discount_changed' and x->>'summary' like 'Gave Ngozi Eze 15% off (was 10%): asked nicely'), 'discount change, with the reason';
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'action' = 'booking_cancelled' and x->>'actor' = 'act.manager@test.invalid' and x->>'summary' like '%guest changed plans%'), 'cancellation by the manager, with the reason';
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'action' = 'rooms_blocked' and x->>'summary' like 'Blocked 1 Standard room%repairs%'), 'blocked room';
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'action' = 'room_type_changed' and x->>'summary' like 'Room type Standard: price ₦30,000 to ₦35,000'), 'room type change';
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'summary' = 'Changed the setting CHECKOUT_TIME to 11:00 AM'), 'a harmless setting shows its value';
  assert exists (select 1 from jsonb_array_elements(feed) x where x->>'summary' = 'Changed the setting WIFI_PASSWORD'), 'a password setting is recorded without its value';
  assert not feed::text like '%topsecret123%', 'the secret never appears in the log';
  assert (select count(*) from jsonb_array_elements(feed) x where x->>'action' = 'signed_in') = 1, 'two sign-ins within 30 minutes make one row';

  -- the bot (no login) books: recorded as automatic, on Telegram
  reset role;
  perform set_config('request.jwt.claims', '', true);                    -- the bot and the scheduler have no staff login
  insert into guests (hotel_id, name) values (h, 'Chi Obi') returning id into g;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, g, 'Standard', t + 10, t + 11, 'telegram') returning id into bot;
  insert into hotel_settings (hotel_id, key, value) values (h, 'BOT_LEARNED', 'x');          -- an automatic write: not logged
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'act.manager@test.invalid', 'role', 'authenticated')::text, true);
  feed := activity_feed(h, now() - interval '1 hour', now() + interval '1 hour', '(automatic)');
  assert jsonb_array_length(feed) = 1 and feed->0->>'summary' like 'Booked Standard for Chi Obi%on Telegram' and feed->0->>'actor' is null, 'the bot''s booking is automatic: ' || feed::text;

  -- filters: by person and by kind
  assert jsonb_array_length(activity_feed(h, now() - interval '1 hour', now() + interval '1 hour', 'act.staff@test.invalid')) = (select count(*) from activity_log where hotel_id = h and actor = 'act.staff@test.invalid'), 'filter by person';
  assert jsonb_array_length(activity_feed(h, now() - interval '1 hour', now() + interval '1 hour', null, 'payment')) = 1, 'filter by kind';
  assert jsonb_array_length(activity_feed(h, now() + interval '1 hour', now() + interval '2 hours')) = 0, 'filter by time';

  -- per-person summary
  r := activity_summary(h, now() - interval '1 hour', now() + interval '1 hour');
  assert exists (select 1 from jsonb_array_elements(r) x where x->>'actor' = 'act.staff@test.invalid' and (x->>'bookings')::int = 1 and (x->>'payments')::int = 1 and (x->>'check_ins')::int = 1 and (x->>'sign_ins')::int = 1 and x->>'name' = 'Amaka'), 'Amaka: 1 booking, 1 payment, 1 check-in, 1 sign-in: ' || r::text;
  assert exists (select 1 from jsonb_array_elements(r) x where x->>'actor' = 'act.manager@test.invalid' and (x->>'cancellations')::int = 1), 'Tunde: 1 cancellation';
  assert exists (select 1 from jsonb_array_elements(r) x where x->>'actor' is null and (x->>'bookings')::int = 1), 'automatic: the bot''s booking';

  -- front desk cannot read the log, and nobody can change it from the dashboard
  perform set_config('request.jwt.claims', json_build_object('email', 'act.staff@test.invalid', 'role', 'authenticated')::text, true);
  ok := false; begin perform activity_feed(h, now() - interval '1 hour', now() + interval '1 hour'); exception when others then ok := sqlerrm like '%Only a manager%'; end;
  assert ok, 'staff cannot read the feed';
  ok := false; begin perform activity_summary(h, now() - interval '1 hour', now() + interval '1 hour'); exception when others then ok := sqlerrm like '%Only a manager%'; end;
  assert ok, 'staff cannot read the summary';
  select count(*) into n from activity_log where hotel_id = h;
  assert n = 0, 'a direct select as front desk returns nothing (row-level security)';
  perform set_config('request.jwt.claims', json_build_object('email', 'act.manager@test.invalid', 'role', 'authenticated')::text, true);
  ok := false; begin delete from activity_log where hotel_id = h; exception when insufficient_privilege then ok := true; end;
  assert ok, 'not even a manager can delete log rows';
  ok := false; begin update activity_log set summary = 'edited' where hotel_id = h; exception when insufficient_privilege then ok := true; end;
  assert ok, 'or edit them';
  -- another hotel's manager sees nothing of this hotel
  perform set_config('request.jwt.claims', json_build_object('email', 'act.other@test.invalid', 'role', 'authenticated')::text, true);
  ok := false; begin perform activity_feed(h, now() - interval '1 hour', now() + interval '1 hour'); exception when others then ok := sqlerrm like '%Only a manager%'; end;
  assert ok, 'another hotel''s manager cannot read this hotel''s log';
  reset role;
  raise exception 'ALL OK';
end $$;
