-- Test for sql/055_staff_alerts.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/055_staff_alerts.sql execution/test_staff_alerts.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); g uuid; b1 uuid; b2 uuid; b3 uuid; b4 uuid; b5 uuid; grp uuid := gen_random_uuid();
  t date := (now() at time zone 'Africa/Lagos')::date; v jsonb; n int; denied boolean; em text := 'desk@test.invalid';
begin
  insert into hotels (id, slug, name) values (h, 'alert-a', 'Alert A'), (h2, 'alert-b', 'Alert B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'staff', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 5, 30000), (h2, 'Standard', 5, 1);
  insert into guests (hotel_id, name, phone) values (h, 'Chi Obi', '08030000000') returning id into g;

  -- a booking by a person at the desk: one "booked" line carrying their login
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, g, 'Standard', t, t + 2, 'walk-in', 'booked') returning id into b1;
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, b1, 20000, 'Transfer');
  assert (select count(*) from staff_alerts where booking_id = b1 and kind = 'booked' and actor = em) = 1, 'a walk-in is announced with who entered it';

  -- the Telegram bot announces its own bookings, so no second message
  perform set_config('request.jwt.claims', '{}', true);
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, g, 'Standard', t + 5, t + 6, 'telegram') returning id into b2;
  assert (select count(*) from staff_alerts where booking_id = b2) = 0, 'a Telegram booking is not announced twice';

  -- the website, the phone assistant (no login): announced, with no person
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, g, 'Standard', t + 7, t + 8, 'online') returning id into b3;
  assert (select actor from staff_alerts where booking_id = b3 and kind = 'booked') is null, 'an online booking has no staff login';

  -- a booking of three rooms is three lines (the function joins them into one message)
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, group_id) select h, g, 'Standard', t + 9, t + 10, 'phone', grp from generate_series(1, 3);
  assert (select count(*) from staff_alerts where booking_id in (select id from bookings where group_id = grp)) = 3, 'one line per room';

  -- check in by a person
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);
  update bookings set status = 'checked_in', checked_in_at = now() where id = b1;
  assert (select count(*) from staff_alerts where booking_id = b1 and kind = 'checked_in' and actor = em) = 1, 'a check-in is announced';
  update bookings set status = 'checked_in' where id = b1;
  assert (select count(*) from staff_alerts where booking_id = b1 and kind = 'checked_in') = 1, 'saving the same status again says nothing';

  -- check out by a person, even long after the day (a person did it)
  update bookings set check_in = t - 5, check_out = t - 1 where id = b1;
  update bookings set status = 'checked_out', checked_out_at = now() where id = b1;
  assert (select count(*) from staff_alerts where booking_id = b1 and kind = 'checked_out') = 1, 'a person checking someone out is a check-out';

  -- a guest's own tap in Telegram (no login) on the check-out day: a check-out
  perform set_config('request.jwt.claims', '{}', true);
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, g, 'Standard', t - 1, t, 'phone', 'checked_in') returning id into b4;
  update bookings set status = 'checked_out', checked_out_at = now() where id = b4;
  assert (select count(*) from staff_alerts where booking_id = b4 and kind = 'checked_out') = 1, 'a guest checking out on the day is a check-out';

  -- the scheduler closing a stay that ended before today: one summary kind
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source, status) values (h, g, 'Standard', t - 3, t - 1, 'phone', 'checked_in') returning id into b5;
  update bookings set status = 'checked_out', checked_out_at = now() where id = b5;
  assert (select count(*) from staff_alerts where booking_id = b5 and kind = 'auto_closed') = 1, 'a stay closed by the scheduler is an auto_closed line';

  -- the hotel can switch it off
  insert into hotel_settings (hotel_id, key, value) values (h, 'BOOKING_ALERTS', 'off');
  n := (select count(*) from staff_alerts);
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, g, 'Standard', t + 20, t + 21, 'walk-in');
  assert (select count(*) from staff_alerts) = n, 'BOOKING_ALERTS off: nothing is written';
  delete from hotel_settings where hotel_id = h and key = 'BOOKING_ALERTS';

  -- the other hotel is not mixed in
  assert (select count(*) from staff_alerts where hotel_id = h2) = 0, 'no lines for a hotel that did nothing';

  -- a broken alert table never stops a booking
  alter table staff_alerts rename to staff_alerts_gone;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, g, 'Standard', t + 30, t + 31, 'walk-in');
  assert exists (select 1 from bookings where hotel_id = h and check_in = t + 30), 'the booking is saved even when the alert cannot be';
  alter table staff_alerts_gone rename to staff_alerts;

  -- claiming: the lines come back with what the message needs, once
  v := claim_staff_alerts();
  assert (select count(*) from jsonb_array_elements(v) e where (e->>'hotel_id')::uuid = h) = (select count(*) from staff_alerts where hotel_id = h), 'every waiting line of this hotel is taken';
  assert (select count(*) from jsonb_array_elements(v) e where e->>'kind' = 'booked' and e->'booking'->>'guest' = 'Chi Obi' and e->>'by' = 'Tolani'
            and (e->'booking'->>'total')::numeric = 120000 and (e->'booking'->>'paid')::numeric = 20000 and e->'booking'->>'method' = 'Transfer') = 1,
         'the desk booking carries who, the guest, the total, what was paid and how';
  assert (select count(*) from jsonb_array_elements(v) e where e->'booking'->>'phone' = '08030000000') > 0, 'the phone is there for a new booking';
  assert jsonb_array_length(claim_staff_alerts()) = 0, 'a line already taken is not handed out again at once';

  -- reporting back
  perform finish_staff_alerts((select array_agg((e->>'id')::bigint) from jsonb_array_elements(v) e where e->>'kind' = 'booked'), true, null);
  assert (select count(*) from staff_alerts where kind = 'booked' and sent_at is null) = 0, 'sent lines are marked';
  perform finish_staff_alerts((select array_agg((e->>'id')::bigint) from jsonb_array_elements(v) e where e->>'kind' = 'checked_in'), false, 'telegram said no');
  update staff_alerts set claimed_at = now() - interval '3 minutes' where sent_at is null;
  assert (select count(*) from jsonb_array_elements(claim_staff_alerts()) e where e->>'kind' = 'checked_in') = 1, 'a failed line is tried again after 2 minutes';
  update staff_alerts set claimed_at = now() - interval '3 minutes', tries = 5 where sent_at is null;
  assert jsonb_array_length(claim_staff_alerts()) = 0, 'after 5 tries a line is left alone';

  -- a booking deleted before its message went out: the line comes back with no booking, so the function can drop it
  insert into staff_alerts (hotel_id, kind, booking_id) values (h, 'booked', gen_random_uuid());
  assert (select count(*) from jsonb_array_elements(claim_staff_alerts()) e where e->'booking' = 'null'::jsonb) = 1, 'a line whose booking is gone has no booking';

  -- nobody but the server may read or call any of it
  set local role authenticated;
  denied := false; begin perform count(*) from staff_alerts; exception when insufficient_privilege then denied := true; end;
  assert denied, 'staff cannot read the alert table';
  denied := false; begin perform claim_staff_alerts(); exception when insufficient_privilege then denied := true; end;
  assert denied, 'staff cannot claim';
  reset role; set local role anon;
  denied := false; begin perform finish_staff_alerts(array[1::bigint], true); exception when insufficient_privilege then denied := true; end;
  assert denied, 'visitors cannot report';
  reset role;

  -- the nudge runs without error, and the two jobs exist
  perform flush_staff_alerts();
  assert (select count(*) from cron.job where jobname in ('staff-alerts-flush', 'staff-alerts-clean')) = 2, 'both jobs are scheduled';
  update staff_alerts set created_at = now() - interval '15 days' where kind = 'auto_closed';
  execute (select command from cron.job where jobname = 'staff-alerts-clean');
  assert (select count(*) from staff_alerts where kind = 'auto_closed') = 0 and (select count(*) from staff_alerts where kind = 'booked') > 0, 'old lines are cleaned, new ones stay';

  raise exception 'ALL OK';
end $$;
