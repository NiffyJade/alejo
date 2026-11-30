-- Test for sql/035_early_checkout.sql. Before 035 is applied, as a DRY RUN:
--   python -I -X utf8 execution/dry_run_sql.py sql/035_early_checkout.sql execution/test_early_checkout.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; g uuid; b_early uuid; b_same uuid; b_due uuid; b_over uuid; b_old uuid; r jsonb; n int;
begin
  insert into hotels (id, slug, name) values (h, 'eco-test', 'Early Checkout Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 5, 30000);
  insert into staff_users (hotel_id, email, name, role) values (h, 'eco.staff@test.invalid', 'S', 'staff');
  insert into guests (hotel_id, name) values (h, 'G') returning id into g;
  -- in since 2 nights ago, booked 5 nights (leaves in 3 more), paid 150,000 up front
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, checked_in_at) values (h, g, 'Studio', t - 2, t + 3, 'checked_in', now()) returning id into b_early;
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, b_early, 150000, 'transfer');
  -- arrived today, booked 3 nights, leaves today
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, checked_in_at) values (h, g, 'Studio', t, t + 3, 'checked_in', now()) returning id into b_same;
  -- due out today, and one who stayed past the booked day
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, checked_in_at) values (h, g, 'Studio', t - 2, t, 'checked_in', now()) returning id into b_due;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, checked_in_at) values (h, g, 'Studio', t - 3, t - 1, 'checked_in', now()) returning id into b_over;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'eco.staff@test.invalid', 'role', 'authenticated')::text, true);

  r := staff_set_status(b_early, 'checkout');
  assert (r->>'ok')::boolean and (r->>'nights_removed')::int = 3 and (r->>'check_out')::date = t, 'leaving 3 nights early: stay ends today: ' || r::text;
  r := staff_set_status(b_same, 'checkout');
  assert (r->>'nights_removed')::int = 2 and (r->>'check_out')::date = t + 1, 'arrived and left today: one night is kept: ' || r::text;
  r := staff_set_status(b_due, 'checkout');
  assert (r->>'nights_removed')::int = 0 and (r->>'check_out')::date = t, 'on the booked day: dates kept';
  r := staff_set_status(b_over, 'checkout');
  assert (r->>'nights_removed')::int = 0 and (r->>'check_out')::date = t - 1, 'after the booked day: dates kept';
  reset role;

  assert (select status = 'checked_out' and check_in = t - 2 and check_out = t from bookings where id = b_early), 'stay is 2 nights now';
  assert (select coalesce(sum(amount), 0) from booking_payments where booking_id = b_early) = 150000, 'payments are never changed';
  assert rooms_free(h, 'Studio', t, t + 1) = 5, 'all the rooms are free tonight';

  -- Earnings counts only the nights used (2 x 30,000 for the early one, 1 for the same-day one, 2 + 2 for the others)
  insert into staff_users (hotel_id, email, name, role) values (h, 'eco.owner@test.invalid', 'O', 'owner');
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'eco.owner@test.invalid', 'role', 'authenticated')::text, true);
  r := earnings_report(h, t - 5, t + 5);
  reset role;
  assert (r->'totals'->>'nights_sold')::int = 2 + 1 + 2 + 2, 'nights sold = nights used: ' || (r->'totals'->>'nights_sold');

  -- the repair: a stay checked out early before this file (dates never moved) now ends on its checkout day
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, checked_in_at, checked_out_at)
  values (h, g, 'Studio', t - 4, t + 2, 'checked_out', now() - interval '4 days', now() - interval '1 day') returning id into b_old;
  update bookings b set check_out = greatest((b.checked_out_at at time zone hotel_tz(b.hotel_id))::date, b.check_in + 1)
  where b.status = 'checked_out' and b.checked_out_at is not null and b.hotel_id = h
    and greatest((b.checked_out_at at time zone hotel_tz(b.hotel_id))::date, b.check_in + 1) < b.check_out;
  get diagnostics n = row_count;
  assert n = 1 and (select check_out from bookings where id = b_old) = t - 1, 'the repair ends an old early checkout on its checkout day';
  raise exception 'ALL OK';
end $$;
