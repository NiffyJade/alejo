-- Test for sql/054_web_searches.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/054_web_searches.sql execution/test_web_searches.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); n int; denied boolean; d date := current_date + 3;
  em text := 'search-manager@test.invalid'; es text := 'search-staff@test.invalid';
begin
  insert into hotels (id, slug, name) values (a, 'search-a', 'Search A'), (b, 'search-b', 'Search B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'M', 'manager', a), (es, 'S', 'staff', a);
  insert into web_searches (hotel_id, visitor, check_in, check_out, picked, rooms) values
    (a, 'v1', d, d + 1, 'Suite x1', '[{"type":"Suite","qty":1}]'), (b, 'v1', d, d + 1, 'Suite x1', '[]');
  insert into web_searches (hotel_id, visitor, check_in, check_out, picked, rooms, at) values (a, 'v0', d, d + 1, 'Suite x1', '[]', now() - interval '31 days');

  -- the same visitor, stay and rooms again: one row, with the newest answer
  insert into web_searches (hotel_id, visitor, check_in, check_out, picked, rooms, is_full) values (a, 'v1', d, d + 1, 'Suite x1', '[{"type":"Suite","qty":1,"free":0}]', true)
    on conflict (hotel_id, visitor, check_in, check_out, picked) do update set at = excluded.at, rooms = excluded.rooms, is_full = excluded.is_full;
  assert (select count(*) = 1 and bool_and(is_full) from web_searches where hotel_id = a and visitor = 'v1'), 'a repeat is one row';
  denied := false; begin insert into web_searches (hotel_id, visitor, check_in, check_out, picked, rooms) values (a, 'v9', d, d, 'x', '[]'); exception when check_violation then denied := true; end;
  assert denied, 'a stay needs a night';

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);
  assert (select count(*) from web_searches where hotel_id = a) = 1, 'a manager reads their hotel''s last 30 days';
  assert (select count(*) from web_searches where hotel_id = b) = 0, 'never another hotel''s';
  denied := false; begin delete from web_searches where hotel_id = a; exception when insufficient_privilege then denied := true; end;
  assert denied, 'a manager cannot delete';

  reset role; set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', es, 'role', 'authenticated')::text, true);
  assert (select count(*) from web_searches where hotel_id = a) = 0, 'ordinary staff do not read them';

  reset role; set local role anon; perform set_config('request.jwt.claims', '{}', true);
  denied := false; begin select count(*) into n from web_searches; exception when insufficient_privilege then denied := true; end;
  assert denied, 'visitors cannot read';

  reset role;
  execute (select command from cron.job where jobname = 'web-searches-30-days');
  assert (select count(*) from web_searches where hotel_id = a) = 1, 'the old row is deleted, the new one stays';

  raise exception 'ALL OK';
end $$;
