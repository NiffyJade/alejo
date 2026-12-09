-- Test for sql/047_staff_names.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/047_staff_names.sql execution/test_staff_names.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare h uuid := gen_random_uuid(); other uuid := gen_random_uuid(); r jsonb; denied boolean; t date; b uuid; p uuid;
begin
  insert into hotels (id, slug, name) values (h, 'names-test', 'Names Test'), (other, 'names-other', 'Names Other');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 2, 30000);
  insert into staff_users (hotel_id, email, name, role) values
    (h, 'nm.desk@test.invalid', 'Tola Desk', 'staff'), (h, 'nm.boss@test.invalid', 'Bisi Boss', 'manager'), (h, 'nm.left@test.invalid', 'Kemi Left', 'staff'),
    (other, 'nm.stranger@test.invalid', 'Other Hotel Person', 'owner');
  delete from staff_users where hotel_id = h and email = 'nm.left@test.invalid';

  perform set_config('request.jwt.claims', json_build_object('email', 'nm.desk@test.invalid', 'role', 'authenticated')::text, true);
  set local role authenticated;
  r := staff_names(h);
  assert r ->> 'nm.desk@test.invalid' = 'Tola Desk' and r ->> 'nm.boss@test.invalid' = 'Bisi Boss', 'front desk sees colleague names: ' || r::text;
  assert r ->> 'nm.left@test.invalid' = 'Kemi Left', 'someone removed keeps their name: ' || r::text;
  assert not (r ? 'nm.stranger@test.invalid'), 'no one from another hotel';
  denied := false; begin perform staff_names(other); exception when insufficient_privilege then denied := true; end;
  assert denied, 'not another hotel';
  denied := false; begin perform person_name(h, 'nm.boss@test.invalid'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'the helper is internal';

  r := staff_create_booking(h, 'Ada Obi', '08030000001', 'Studio', t, t + 1, 'walk-in', null, false, 5000, 'cash');
  reset role;
  select id into p from booking_payments where hotel_id = h;
  perform set_config('request.jwt.claims', json_build_object('email', 'nm.boss@test.invalid', 'role', 'authenticated')::text, true);
  set local role authenticated;
  r := staff_undo_payment(p);
  assert (r ->> 'ok')::boolean, 'undo: ' || r::text;
  reset role;
  assert (select summary like '%recorded by Tola Desk%' and summary not like '%@%' from activity_log where hotel_id = h and action = 'payment_removed'), 'the log names the person';

  raise exception 'ALL OK';
end $$;
