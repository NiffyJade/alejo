-- Test for sql/045_group_bookings_agreed_price_undo.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/045_group_bookings_agreed_price_undo.sql execution/test_group_bookings.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; ids uuid[]; b1 uuid; p uuid; s uuid; sb uuid; n int; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'group-test', 'Group Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 4, 30750), (h, 'Apartment', 2, 120000);
  insert into staff_users (hotel_id, email, name, role) values
    (h, 'grp.staff@test.invalid', 'Front', 'staff'), (h, 'grp.other@test.invalid', 'Other Desk', 'staff'), (h, 'grp.manager@test.invalid', 'Boss', 'manager');

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- two Studios at an agreed 25,325 and one Apartment at an agreed 99,999.50, 19 nights, one payment of 1,000,325
  r := staff_create_group(h, 'Ada Obi', '08030000001', t, t + 19,
         '[{"type":"Studio","qty":2,"price":25325},{"type":"apartment","qty":1,"price":99999.5}]', 'walk-in', false, 1000325, 'transfer');
  assert (r ->> 'ok')::boolean and (r ->> 'rooms')::int = 3 and (r ->> 'nights')::int = 19, 'three rooms: ' || r::text;
  assert (r ->> 'total')::numeric = 19 * (25325 * 2 + 99999.5), 'the total is the agreed prices exactly: ' || (r ->> 'total');
  select array_agg((x)::uuid) into ids from jsonb_array_elements_text(r -> 'ids') x;
  b1 := ids[1];
  reset role;
  assert (select count(distinct guest_id) = 1 and count(distinct group_id) = 1 and count(group_id) = 3 from bookings where id = any(ids)), 'one guest, one group';
  assert (select net_rate = 25325 and agreed_rate = 25325 and discount_percent = 17.64 and nightly_rate = 30750 from bookings where id = b1), 'agreed price kept, percentage worked out';
  assert (select sum(amount) = 1000325 and count(*) = 3 and count(distinct batch_id) = 1 and bool_and(amount > 0) from booking_payments where booking_id = any(ids)), 'one payment shared over the rooms';
  assert (select amount = 19 * 25325 from booking_payments where booking_id = b1), 'the first room is paid in full';
  assert (select amount = 1000325 - 2 * 19 * 25325 from booking_payments where booking_id = ids[3]), 'the rest goes on the next';

  -- the rest of the money, recorded for the whole group from any of its rooms: nothing left owing
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_record_group_payment(ids[3], 19 * (25325 * 2 + 99999.5) - 1000325, 'cash');
  assert (r ->> 'ok')::boolean and (r ->> 'total_paid')::numeric = 19 * (25325 * 2 + 99999.5), 'all paid: ' || r::text;
  reset role;
  assert (select bool_and((b.check_out - b.check_in) * b.net_rate = (select sum(amount) from booking_payments p where p.booking_id = b.id)) from bookings b where b.id = any(ids)), 'each room is exactly paid';

  -- all or nothing: only 2 Apartments exist and 1 is taken
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_group(h, 'Bola', '08030000002', t, t + 2, '[{"type":"Studio","qty":2},{"type":"Apartment","qty":2}]', 'walk-in', false, 5000, 'cash');
  assert r ->> 'reason' = 'sold_out' and r ->> 'room_type' = 'Apartment', 'sold out: ' || r::text;
  reset role;
  assert (select count(*) from bookings where hotel_id = h) = 3 and not exists (select 1 from guests where hotel_id = h and name = 'Bola'), 'nothing was entered';

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_create_group(h, 'X', null, t, t + 1, '[]')->>'reason' = 'room_type', 'no rooms';
  assert staff_create_group(h, 'X', null, t, t + 1, '[{"type":"Studio","qty":0}]')->>'reason' = 'room_number_of', 'zero rooms';
  assert staff_create_group(h, 'X', null, t, t + 1, '[{"type":"Studio","qty":31}]')->>'reason' = 'room_number_of', 'too many';
  assert staff_create_group(h, 'X', null, t, t + 1, '[{"type":"Studio","qty":1,"price":30751}]')->>'reason' = 'price', 'a price above the list price';
  assert staff_create_group(h, 'X', null, t, t + 1, '[{"type":"Studio","qty":1,"price":-1}]')->>'reason' = 'price', 'a negative price';

  -- one room with no discount is not a group
  r := staff_create_group(h, 'Chi', '08030000003', t + 30, t + 31, '[{"type":"Studio","qty":1}]', 'phone', false, 325, 'cash');
  assert (r ->> 'rooms')::int = 1 and (r ->> 'total')::numeric = 30750, 'single: ' || r::text;
  s := (r ->> 'booking_id')::uuid;
  reset role;
  assert (select group_id is null and net_rate = 30750 and agreed_rate is null from bookings where id = s), 'plain booking';
  assert (select amount = 325 and batch_id is null from booking_payments where booking_id = s), '325 is accepted';

  -- the agreed price on an existing stay, and back again; a percentage clears the agreed price
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_set_discount(s, 0, 'regular', 28350);
  assert (r ->> 'net_rate')::numeric = 28350 and (r ->> 'total')::numeric = 28350, 'agreed price: ' || r::text;
  r := staff_set_discount(s, 0, 'regular', 28349);
  assert (r ->> 'net_rate')::numeric = 28349, 'changed by one naira';
  r := staff_set_discount(s, 10);
  assert (r ->> 'net_rate')::numeric = 27675, 'percentage again: ' || r::text;
  r := staff_set_discount(s, 0, null, 30750);
  assert (r ->> 'net_rate')::numeric = 30750 and (r ->> 'discount_percent')::numeric = 0, 'the list price removes the discount';
  reset role;
  assert (select agreed_rate is null and discount_by is null from bookings where id = s), 'cleared';

  -- front desk cap applies to an agreed price too
  insert into hotel_settings (hotel_id, key, value) values (h, 'DISCOUNT_STAFF_MAX_PERCENT', '10');
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_set_discount(s, 0, null, 20000)->>'reason' = 'discount_limit', 'above the cap by price';
  assert staff_create_group(h, 'X', null, t + 40, t + 41, '[{"type":"Studio","qty":1,"price":20000}]')->>'reason' = 'discount_limit', 'and on a new booking';
  reset role;
  delete from hotel_settings where hotel_id = h;

  -- undo: another desk login cannot undo it, the person who recorded it can, today
  select id into p from booking_payments where booking_id = s;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.other@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_undo_payment(p)->>'reason' = 'undo_not_yours', 'someone else''s payment';
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_undo_payment(p);
  assert (r ->> 'ok')::boolean and (r ->> 'amount')::numeric = 325, 'own payment undone: ' || r::text;
  assert staff_undo_payment(p)->>'reason' = 'not_found', 'only once';
  reset role;
  assert not exists (select 1 from booking_payments where booking_id = s), 'gone';
  assert (select count(*) from activity_log where hotel_id = h and action = 'payment_removed' and actor = 'grp.staff@test.invalid' and summary like 'Undid a payment of ₦325 (cash, recorded by %)%') = 1, 'and written down';

  -- an old payment: only a manager. Undoing one share of a shared payment undoes the whole of it
  update booking_payments set created_at = now() - interval '3 days' where hotel_id = h;
  select id into p from booking_payments where booking_id = ids[1] and method = 'transfer';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_undo_payment(p)->>'reason' = 'undo_not_yours', 'not today';
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.manager@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_undo_payment(p);
  assert (r ->> 'amount')::numeric = 1000325 and (r ->> 'rooms')::int = 3, 'the whole shared payment: ' || r::text;
  reset role;
  assert (select coalesce(sum(amount), 0) = 19 * (25325 * 2 + 99999.5) - 1000325 from booking_payments where booking_id = any(ids)), 'only the other payment is left';

  -- service payments can be undone too
  insert into hotel_services (hotel_id, name, price, unit) values (h, 'Hall', 50000, 'per_event') returning id into sb;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_create_service_booking(h, sb, 'Dayo', null, t + 3, t + 3, null, null, 1, 50000, 325, 'walk-in', null, 'cash');
  assert (r ->> 'ok')::boolean, 'service booked: ' || r::text;
  reset role;
  select id into p from service_payments where hotel_id = h;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert (staff_undo_service_payment(p)->>'ok')::boolean, 'undone';
  reset role;
  assert (select paid = 0 from service_bookings where hotel_id = h) and not exists (select 1 from service_payments where hotel_id = h), 'the total follows';

  -- visitors cannot call any of it, and a login cannot call the sharing step directly
  set local role anon;
  denied := false;
  begin perform staff_undo_payment(p); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a visitor cannot undo';
  reset role;
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'grp.staff@test.invalid', 'role', 'authenticated')::text, true);
  denied := false;
  begin perform spread_payment(ids, 5, 'cash', null, 'x'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'spread_payment is internal';
  reset role;

  raise exception 'ALL OK';
end $$;
