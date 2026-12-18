-- Test for sql/064_overdue_push.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/064_overdue_push.sql execution/test_overdue_push.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); desk text := 'desk-od@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; v jsonb; ids uuid[]; n int; key text := repeat('k', 87);
  at_local timestamptz;
begin
  -- the checkout time is read as the dashboard reads it (the table in execution/test_stay.js)
  assert (select array_agg(checkout_minutes(x) order by o) from unnest(array['12:00 noon','12:00 PM','noon','','11am','11.30 a.m.','2pm','2:30 PM','12:00 AM','12:30 PM','10:30','25:00','9:99','by 12:00 noon','Checkout is 1 PM', null]) with ordinality u(x, o))
         = array[720,720,720,720,660,690,840,870,0,750,630,720,720,720,780,720], 'checkout times';

  insert into hotels (id, slug, name) values (h, 'od-a', 'Od A'), (h2, 'od-b', 'Od B');
  insert into staff_users (email, name, role, hotel_id) values (desk, 'Tolani', 'staff', h), (desk, 'Tolani', 'staff', h2);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 12, 20000), (h2, 'Studio', 12, 20000);
  insert into hotel_settings (hotel_id, key, value) values (h, 'CHECKOUT_TIME', '11am');
  perform set_config('request.jwt.claims', json_build_object('email', desk, 'role', 'authenticated')::text, true);

  r := staff_create_group(h, 'Leaving Today', '08030000011', t, t + 1, '[{"type":"Studio","qty":2}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  update bookings set status = 'checked_in', check_in = t - 1, check_out = t where id = any(ids);
  r := staff_create_group(h, 'Staying On', '08030000012', t, t + 2, '[{"type":"Studio","qty":1}]', 'walk-in');
  update bookings set status = 'checked_in' where id = ((r->'ids'->>0))::uuid;
  r := staff_create_group(h, 'Not Arrived', '08030000013', t, t + 1, '[{"type":"Studio","qty":1}]', 'walk-in');
  update bookings set check_in = t - 1, check_out = t where id = ((r->'ids'->>0))::uuid;

  -- nobody has a device: nothing is queued and nothing is marked as told
  at_local := (t + time '18:00') at time zone 'Africa/Lagos';
  perform push_overdue(at_local);
  assert (select count(*) from push_overdue_sent where booking_id = any(ids)) = 0, 'not marked without a device';
  assert push_save(h, 'https://fcm.googleapis.com/fcm/send/od', key, 'authauthauth', array['booking'])->>'ok' = 'true', 'saved';
  delete from push_events where hotel_id = h;

  -- 11am hotel: not at 11:29, yes at 11:30, and only once
  perform push_overdue((t + time '11:29') at time zone 'Africa/Lagos');
  assert (select count(*) from push_events where hotel_id = h) = 0, 'too early';
  perform push_overdue((t + time '11:30') at time zone 'Africa/Lagos');
  assert (select count(*) from push_events where hotel_id = h and kind = 'booking' and sub = 'overdue' and booking_id = any(ids)) = 2, 'both rooms';
  assert (select count(*) from push_events where hotel_id = h) = 2, 'not the guest staying on, not the one who never arrived';
  perform push_overdue((t + time '11:35') at time zone 'Africa/Lagos');
  assert (select count(*) from push_events where hotel_id = h) = 2, 'told once';

  -- the sender gets the guest and room with each line
  v := claim_push_events(500);
  assert (select count(*) from jsonb_array_elements(v->'events') e where e->>'sub' = 'overdue' and e->'booking'->>'guest' = 'Leaving Today') = 2, 'sender has the booking';

  -- extended to tomorrow: the Telegram stamp is cleared, and tomorrow it is announced again
  update bookings set checkout_overdue_alert_sent_at = now() where id = any(ids);
  update bookings set checkout_overdue_alert_sent_at = now() where id = ids[2];
  assert (select count(*) from bookings where id = any(ids) and checkout_overdue_alert_sent_at is not null) = 2, 'stamping alone keeps the stamp';
  assert staff_set_checkout(ids[1], t + 1)->>'ok' = 'true', 'extended';
  assert (select checkout_overdue_alert_sent_at from bookings where id = ids[1]) is null, 'telegram stamp cleared';
  assert (select checkout_overdue_alert_sent_at from bookings where id = ids[2]) is not null, 'the other room keeps its stamp';
  perform push_overdue((t + time '12:00') at time zone 'Africa/Lagos');
  assert (select count(*) from push_events where hotel_id = h) = 2, 'not today any more';
  perform push_overdue((t + 1 + time '11:30') at time zone 'Africa/Lagos');
  assert (select count(*) from push_events where hotel_id = h and booking_id = ids[1]) = 2, 'announced on the new day';

  assert not has_function_privilege('authenticated', 'push_overdue(timestamptz)', 'execute'), 'private';
  assert not has_table_privilege('authenticated', 'push_overdue_sent', 'select'), 'private table';
  assert exists (select 1 from cron.job where jobname = 'push-overdue'), 'scheduled';
  raise exception 'ALL OK';
end $$;
