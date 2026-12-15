-- Test for sql/053_web_chats.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/053_web_chats.sql execution/test_web_chats.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); n int; denied boolean;
  em text := 'chat-manager@test.invalid'; es text := 'chat-staff@test.invalid';
begin
  insert into hotels (id, slug, name) values (a, 'chat-a', 'Chat A'), (b, 'chat-b', 'Chat B');
  insert into staff_users (email, name, role, hotel_id) values (em, 'M', 'manager', a), (es, 'S', 'staff', a);
  insert into web_chats (hotel_id, convo, question, reply) values (a, 't1', 'Do you have parking?', 'Yes.'), (b, 't2', 'Other hotel', 'x');
  insert into web_chats (hotel_id, convo, question, reply, at) values (a, 't0', 'Old one', 'x', now() - interval '31 days');

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);
  assert (select count(*) from web_chats where hotel_id = a) = 1, 'a manager reads their hotel''s chats of the last 30 days only';
  assert (select count(*) from web_chats where hotel_id = b) = 0, 'never another hotel''s';
  denied := false; begin delete from web_chats where hotel_id = a; exception when insufficient_privilege then denied := true; end;
  assert denied, 'a manager cannot delete';
  denied := false; begin insert into web_chats (hotel_id, convo, question, reply) values (a, 'z', 'q', 'r'); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a manager cannot add';

  reset role; set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', es, 'role', 'authenticated')::text, true);
  assert (select count(*) from web_chats where hotel_id = a) = 0, 'ordinary staff do not read chats';

  reset role; set local role anon; perform set_config('request.jwt.claims', '{}', true);
  denied := false; begin select count(*) into n from web_chats; exception when insufficient_privilege then denied := true; end;
  assert denied, 'visitors cannot read';

  reset role;
  denied := false; begin insert into web_chats (hotel_id, convo, question, reply, outcome) values (a, 'z', 'q', 'r', 'maybe'); exception when check_violation then denied := true; end;
  assert denied, 'only the three outcomes';

  -- the nightly job removes what is older than 30 days and nothing else
  execute (select command from cron.job where jobname = 'web-chats-30-days');
  assert (select count(*) from web_chats where hotel_id = a) = 1, 'the old row is deleted, the new one stays';

  raise exception 'ALL OK';
end $$;
