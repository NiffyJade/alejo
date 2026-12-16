-- Test for sql/062_push_notifications.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/062_push_notifications.sql execution/test_push_notifications.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); mgr text := 'mgr-push@test.invalid'; desk text := 'desk-push@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; v jsonb; ep text := 'https://fcm.googleapis.com/fcm/send/desk';
  ep2 text := 'https://web.push.apple.com/mgr'; key text := repeat('k', 87); ids uuid[]; n int;
  as_desk text; as_mgr text;
begin
  insert into hotels (id, slug, name) values (h, 'push-a', 'Push A'), (h2, 'push-b', 'Push B');
  insert into staff_users (email, name, role, hotel_id) values (desk, 'Tolani', 'staff', h), (mgr, 'Ada', 'manager', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 12, 20000);
  as_desk := json_build_object('email', desk, 'role', 'authenticated')::text;
  as_mgr := json_build_object('email', mgr, 'role', 'authenticated')::text;

  -- nothing is queued for a hotel where nobody switched it on
  perform set_config('request.jwt.claims', as_desk, true);
  perform staff_create_group(h, 'Early Guest', '08030000001', t, t + 1, '[{"type":"Studio","qty":1}]', 'walk-in');
  assert (select count(*) from push_events where hotel_id = h) = 0, 'no line without a device';

  -- switching on: own hotel only, a real push service only, at least one kind
  assert push_save(h2, ep, key, 'authauthauth', array['booking'])->>'reason' = 'denied', 'not another hotel';
  assert push_save(h, 'https://evil.example/x', key, 'authauthauth', array['booking'])->>'reason' = 'device', 'not any server';
  assert push_save(h, 'https://fcm.googleapis.com.evil.example/x', key, 'authauthauth', array['booking'])->>'reason' = 'device', 'not a look-alike';
  assert push_save(h, ep, key, 'authauthauth', array['nonsense'])->>'reason' = 'kinds', 'a kind is needed';
  assert push_save(h, ep, key, 'authauthauth', array['booking', 'request', 'chat', 'payment'])->>'ok' = 'true', 'saved';
  assert push_get(h, ep) @> '["booking","chat"]'::jsonb, 'read back';
  perform set_config('request.jwt.claims', as_mgr, true);
  assert push_get(h, ep) is null, 'another login does not see it';
  assert push_save(h, ep2, key, 'authauthauth', array['booking', 'chat', 'payment'])->>'ok' = 'true', 'manager saved';

  -- a booking of two rooms: a line each, grouped by the sender; the person who did it is noted
  perform set_config('request.jwt.claims', as_desk, true);
  r := staff_create_group(h, 'Big Company', '08030000002', t, t + 2, '[{"type":"Studio","qty":2}]', 'walk-in');
  ids := array(select (jsonb_array_elements_text(r->'ids'))::uuid);
  assert (select count(*) from push_events where hotel_id = h and sub = 'booked' and actor = desk) = 2, 'two booked lines';
  perform staff_set_status(ids[1], 'checkin');
  perform staff_set_status(ids[1], 'checkout');
  assert (select string_agg(sub, ',' order by id) from push_events where booking_id = ids[1]) = 'booked,checked_in,checked_out', 'status changes queued';

  -- requests, a callback, a payment with no booking; phone numbers stay off the lock screen
  perform set_config('request.jwt.claims', '{}', true);
  insert into escalations (hotel_id, question, kind, caller_name, caller_phone) values (h, 'Need towels, call 0803 123 4567', 'request', 'Bola', '0803');
  assert (select title || '|' || body from push_events where hotel_id = h order by id desc limit 1) = 'Guest request|Need towels, call (number in Alejo)', 'request';
  insert into escalations (hotel_id, question, kind, caller_name) values (h, 'Website chat: Do you have a hall?', 'question', 'Chidi');
  assert (select kind || '|' || body from push_events where hotel_id = h order by id desc limit 1) = 'chat|Chidi: Do you have a hall?', 'callback';
  insert into escalations (hotel_id, question, kind, category) values (h, 'PAID BUT NOT BOOKED: Flutterwave received money', 'request', 'booking');
  assert (select kind || '|' || body from push_events where hotel_id = h order by id desc limit 1) = 'payment|Flutterwave received money', 'unbooked payment';

  -- an unanswered website question: one line for one chat, for managers only; an answered one: none
  select count(*) into n from push_events where hotel_id = h and title like 'Website chat:%';
  insert into web_chats (hotel_id, convo, question, reply, outcome) values (h, 'c1', 'Do you have a sauna?', 'no idea', 'unanswered');
  insert into web_chats (hotel_id, convo, question, reply, outcome) values (h, 'c1', 'And a spa?', 'no idea', 'unanswered');
  insert into web_chats (hotel_id, convo, question, reply, outcome) values (h, 'c2', 'Price?', '20,000', 'answered');
  assert (select count(*) from push_events where hotel_id = h and title like 'Website chat:%' and managers) = n + 1, 'one per chat';

  -- a payment that gets recorded
  insert into flw_payments (hotel_id, tx_id, tx_ref, amount, payer_name) values (h, '1', 'push-a-x', 30750, 'Sade');
  update flw_payments set state = 'recorded' where hotel_id = h and tx_id = '1';
  assert (select title from push_events where hotel_id = h order by id desc limit 1) = 'Website payment received', 'payment';

  -- the claim: lines and devices of these hotels only, with who is a manager; a second claim takes nothing
  v := claim_push_events(500);
  assert (select count(*) from jsonb_array_elements(v->'events') e where e->>'hotel_id' = h::text) >= 9, 'lines claimed';
  assert (select count(*) from jsonb_array_elements(v->'subs') s where s->>'hotel_id' = h::text) = 2, 'both devices';
  assert (select (s->>'manager')::boolean from jsonb_array_elements(v->'subs') s where s->>'email' = desk) is false, 'desk is not a manager';
  assert (select (s->>'manager')::boolean from jsonb_array_elements(v->'subs') s where s->>'email' = mgr) is true, 'manager is';
  assert exists (select 1 from jsonb_array_elements(v->'events') e where e->'booking'->>'guest' = 'Big Company' and e->'booking'->>'group_id' is not null), 'booking details';
  v := claim_push_events(500);
  assert (select count(*) from jsonb_array_elements(v->'events') e where e->>'hotel_id' = h::text) = 0, 'not taken twice';

  -- someone taken off the team stops getting them
  delete from staff_users where hotel_id = h and email = desk;
  insert into escalations (hotel_id, question, kind) values (h, 'Another one', 'request');
  v := claim_push_events(500);
  assert (select count(*) from jsonb_array_elements(v->'subs') s where s->>'hotel_id' = h::text) = 1, 'only the manager now';

  -- test button, its limit, switching off, and a device the push service says is gone
  perform set_config('request.jwt.claims', as_mgr, true);
  assert push_test(h, ep)->>'reason' = 'off', 'only your own device';
  assert push_test(h, ep2)->>'ok' = 'true' and push_test(h, ep2)->>'ok' = 'true' and push_test(h, ep2)->>'ok' = 'true', 'three tests';
  assert push_test(h, ep2)->>'reason' = 'wait', 'then wait';
  perform push_forget(ep2, h2);
  assert push_get(h, ep2) is not null, 'off at another hotel leaves this one';
  perform finish_push_events('{}', array(select id from push_subscriptions where endpoint = ep));
  assert not exists (select 1 from push_subscriptions where endpoint = ep), 'gone device removed';
  perform push_forget(ep2);
  assert push_get(h, ep2) is null, 'switched off';
  assert not has_function_privilege('anon', 'push_save(uuid,text,text,text,text[],text)', 'execute'), 'not for visitors';
  assert not has_function_privilege('authenticated', 'claim_push_events(int)', 'execute'), 'claim is for the sender only';

  raise exception 'ALL OK';
end $$;
