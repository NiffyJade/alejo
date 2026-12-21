-- Test for sql/071_auto_checkout.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/071_auto_checkout.sql execution/test_auto_checkout.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid();
  t date := (now() at time zone 'Africa/Lagos')::date;
  before_noon timestamptz; at_noon timestamptz;
  ga uuid; gb uuid; gc uuid; gd uuid; ge uuid;
  owes uuid; paid uuid; stays uuid; old uuid; pair1 uuid; pair2 uuid; other uuid; q text; n int;
begin
  before_noon := (t + time '11:59') at time zone 'Africa/Lagos';
  at_noon := (t + time '12:00') at time zone 'Africa/Lagos';
  insert into hotels (id, slug, name) values (h, 'auto-a-test', 'Auto A'), (h2, 'auto-b-test', 'Auto B');
  insert into hotel_settings (hotel_id, key, value) values (h, 'AUTO_CHECKOUT', 'on'), (h, 'CHECKOUT_TIME', '12:00 noon'), (h2, 'CHECKOUT_TIME', '12:00 noon');
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 9, 20000), (h2, 'Studio', 2, 20000);
  insert into guests (hotel_id, name, phone) values (h, 'Ada Owes', '+2348031111111') returning id into ga;
  insert into guests (hotel_id, name) values (h, 'Bola Paid') returning id into gb;
  insert into guests (hotel_id, name) values (h, 'Chi Stays') returning id into gc;
  insert into guests (hotel_id, name) values (h, 'Dee Pair') returning id into gd;
  insert into guests (hotel_id, name) values (h2, 'Other Hotel') returning id into ge;
  insert into bookings (hotel_id, guest_id, room_type, room_number, check_in, check_out, status) values (h, ga, 'Studio', '101', t - 2, t, 'checked_in') returning id into owes;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, gb, 'Studio', t - 1, t, 'checked_in') returning id into paid;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, gc, 'Studio', t - 1, t + 1, 'checked_in') returning id into stays;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, gc, 'Studio', t - 3, t - 1, 'checked_in') returning id into old;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, gd, 'Studio', t - 1, t, 'checked_in') returning id into pair1;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, gd, 'Studio', t - 1, t, 'checked_in') returning id into pair2;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h2, ge, 'Studio', t - 1, t, 'checked_in') returning id into other;
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, owes, 25000, 'cash'), (h, paid, 20000, 'cash'), (h, old, 40000, 'cash'), (h, pair1, 20000, 'cash');

  perform auto_checkout(before_noon);
  assert (select status from bookings where id = owes) = 'checked_in', 'nothing before noon';
  assert (select status from bookings where id = old) = 'checked_in', 'not even an old one';

  perform auto_checkout(at_noon);
  assert (select count(*) from bookings where id in (owes, paid, old, pair1, pair2) and status = 'checked_out' and checked_out_at = at_noon) = 5, 'all who were due are out';
  assert (select status from bookings where id = stays) = 'checked_in', 'a guest leaving tomorrow stays';
  assert (select status from bookings where id = other) = 'checked_in', 'a hotel without the setting is left alone';
  assert (select check_out = t and check_in = t - 2 from bookings where id = owes), 'the dates are not changed';

  select count(*) into n from escalations where hotel_id = h;
  assert n = 2, 'one item for each guest who owes: ' || n;
  select question into q from escalations where hotel_id = h and guest_id = ga;
  assert q = 'Checked out still owing ₦15,000: Ada Owes, Studio 101, phone +2348031111111.', q;
  select question into q from escalations where hotel_id = h and guest_id = gd;
  assert q = 'Checked out still owing ₦20,000: Dee Pair, Studio, Studio.', q;
  assert (select bool_and(status = 'open' and category = 'unpaid' and kind = 'question' and booking_id is not null) from escalations where hotel_id = h), 'what kind of item';

  perform auto_checkout(at_noon + interval '5 minutes');
  assert (select count(*) from escalations where hotel_id = h) = 2, 'running again adds nothing';

  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, owes, 10000, 'cash');
  assert (select status from escalations where hotel_id = h and guest_id = ga) = 'open', 'part payment keeps it open';
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, owes, 5000, 'transfer'), (h, pair2, 20000, 'transfer');
  assert (select count(*) from escalations where hotel_id = h and status = 'answered') = 2, 'paid in full closes it';

  assert not has_function_privilege('anon', 'auto_checkout(timestamptz)', 'execute'), 'anon cannot run it';
  assert not has_function_privilege('authenticated', 'auto_checkout(timestamptz)', 'execute'), 'nor a signed-in browser';
  raise exception 'ALL OK';
end $$;
