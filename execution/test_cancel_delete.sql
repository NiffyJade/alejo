-- Test for sql/046_cancel_and_delete_bookings.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/046_cancel_and_delete_bookings.sql execution/test_cancel_delete.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; ids uuid[]; one uuid; svc uuid; sb uuid; denied boolean;
  received numeric; value numeric;
begin
  insert into hotels (id, slug, name) values (h, 'cancel-test', 'Cancel Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 4, 30000);
  insert into hotel_services (hotel_id, name, price, unit, exclusive) values (h, 'Event hall', 100000, 'per_event', true) returning id into svc;
  insert into staff_users (hotel_id, email, name, role) values
    (h, 'cx.staff@test.invalid', 'Front', 'staff'), (h, 'cx.manager@test.invalid', 'Boss', 'manager'), (h, 'cx.owner@test.invalid', 'Owner', 'owner');

  perform set_config('request.jwt.claims', json_build_object('email', 'cx.manager@test.invalid', 'role', 'authenticated')::text, true);
  set local role authenticated;

  -- three rooms for 2 nights, 70,000 paid by transfer and 20,000 by cash
  r := staff_create_group(h, 'Ada Obi', '08030000001', t, t + 2, '[{"type":"Studio","qty":3}]', 'walk-in', false, 70000, 'transfer');
  select array_agg((x)::uuid) into ids from jsonb_array_elements_text(r -> 'ids') x;
  perform staff_record_payment(ids[1], 20000, 'cash');
  reset role;
  received := (earnings_totals(h, t, t + 5) ->> 'received')::numeric;
  value := (earnings_totals(h, t, t + 5) ->> 'rooms_value')::numeric;
  assert received = 90000 and value = 180000, 'before: ' || received || ' / ' || value;

  -- front desk can neither cancel nor delete
  perform set_config('request.jwt.claims', json_build_object('email', 'cx.staff@test.invalid', 'role', 'authenticated')::text, true);
  set local role authenticated;
  denied := false; begin perform staff_cancel_booking(ids[1], 'x', true); exception when insufficient_privilege then denied := true; end;
  assert denied, 'staff cannot cancel';
  denied := false; begin perform staff_delete_booking(ids[1]); exception when insufficient_privilege then denied := true; end;
  assert denied, 'staff cannot delete';
  denied := false; begin perform booking_set(ids[1], true); exception when insufficient_privilege then denied := true; end;
  assert denied, 'the helper is internal';

  -- the manager cancels one room and refunds it: 60,000 transfer was on it plus 20,000 cash, each goes back the way it came
  perform set_config('request.jwt.claims', json_build_object('email', 'cx.manager@test.invalid', 'role', 'authenticated')::text, true);
  r := staff_cancel_booking(ids[1], 'guest changed plans', true);
  assert (r ->> 'ok')::boolean and (r ->> 'rooms')::int = 1 and (r ->> 'refunded')::numeric = 80000 and (r ->> 'kept')::numeric = 0, 'refund one room: ' || r::text;
  r := staff_cancel_booking(ids[1]);
  assert r ->> 'reason' = 'already', 'twice: ' || r::text;
  reset role;
  assert (select sum(amount) = 0 from booking_payments where booking_id = ids[1] and method = 'cash'), 'cash back as cash';
  assert (select sum(amount) = 0 from booking_payments where booking_id = ids[1] and method = 'transfer'), 'transfer back as transfer';
  assert (earnings_totals(h, t, t + 5) ->> 'received')::numeric = 10000, 'money received went down by the refund';
  assert (earnings_totals(h, t, t + 5) ->> 'rooms_value')::numeric = 120000, 'the room value went down';

  -- the other two together, money kept: value goes, money stays
  set local role authenticated;
  r := staff_cancel_booking(ids[2], null, false, true);
  assert (r ->> 'ok')::boolean and (r ->> 'rooms')::int = 2 and (r ->> 'refunded')::numeric = 0 and (r ->> 'kept')::numeric = 10000, 'keep: ' || r::text;
  reset role;
  assert (earnings_totals(h, t, t + 5) ->> 'received')::numeric = 10000 and (earnings_totals(h, t, t + 5) ->> 'rooms_value')::numeric = 0, 'kept money still counts';

  -- the owner deletes all three, cancelled ones included: nothing is left in Earnings, and the log has the copies
  perform set_config('request.jwt.claims', json_build_object('email', 'cx.owner@test.invalid', 'role', 'authenticated')::text, true);
  set local role authenticated;
  r := staff_delete_booking(ids[2], true, 'test entry');
  assert (r ->> 'ok')::boolean and (r ->> 'rooms')::int = 3 and (r ->> 'removed')::numeric = 10000, 'delete all: ' || r::text;
  r := staff_delete_booking(ids[2]);
  assert r ->> 'reason' = 'not_found', 'gone: ' || r::text;
  reset role;
  assert not exists (select 1 from bookings where hotel_id = h) and not exists (select 1 from booking_payments where hotel_id = h), 'rows gone';
  assert (earnings_totals(h, t, t + 5) ->> 'received')::numeric = 0 and (earnings_totals(h, t, t + 5) ->> 'refunds')::numeric = 0, 'earnings clean';
  assert (select count(*) = 3 and bool_and(details -> 'booking' ->> 'room_type' = 'Studio' and actor = 'cx.owner@test.invalid')
            from activity_log where hotel_id = h and action = 'booking_deleted'), 'three copies in the log';
  assert (select jsonb_array_length(details -> 'payments') = 4 from activity_log where hotel_id = h and action = 'booking_deleted' and object_id = ids[1]::text), 'with the payments';

  -- a checked-in stay can be deleted (not cancelled), one room only, and the room is free again
  set local role authenticated;
  r := staff_create_group(h, 'Bola Ade', '08030000002', t, t + 1, '[{"type":"Studio","qty":4}]', 'walk-in', true, 120000, 'cash');
  select array_agg((x)::uuid) into ids from jsonb_array_elements_text(r -> 'ids') x;
  one := ids[2];
  assert staff_cancel_booking(one) ->> 'reason' = 'in_house', 'a checked-in stay is not cancelled';
  r := staff_delete_booking(one);
  assert (r ->> 'rooms')::int = 1 and (r ->> 'removed')::numeric = 30000, 'one room: ' || r::text;
  reset role;
  assert (select count(*) = 3 from bookings where hotel_id = h), 'the others stay';
  assert rooms_free(h, 'Studio', t, t + 1) = 1, 'the room is free again';

  -- services: cancel with a refund, then delete another one that kept its money
  set local role authenticated;
  r := staff_create_service_booking(h, svc, 'Chika Eze', '08030000003', t, t, null, null, 1, 100000, 40000, 'walk-in', null, 'cash');
  sb := (r ->> 'id')::uuid;
  r := staff_cancel_service_booking(sb, 'rain', true);
  assert (r ->> 'refunded')::numeric = 40000 and (r ->> 'kept')::numeric = 0, 'service refund: ' || r::text;
  reset role;
  assert (select paid = 0 and status = 'cancelled' from service_bookings where id = sb), 'service paid back to nothing';
  set local role authenticated;
  r := staff_create_service_booking(h, svc, 'Dayo Oni', '08030000004', t + 1, t + 1, null, null, 1, 100000, 25000, 'walk-in', null, 'cash');
  sb := (r ->> 'id')::uuid;
  r := staff_delete_service_booking(sb);
  assert (r ->> 'removed')::numeric = 25000, 'service delete: ' || r::text;
  reset role;
  assert not exists (select 1 from service_payments where booking_id = sb), 'its payments went too';
  assert (earnings_totals(h, t, t + 5) ->> 'received')::numeric = 90000, 'only the three rooms still held count';

  raise exception 'ALL OK';
end $$;
