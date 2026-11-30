-- Test for sql/033_bot_history_by_chat.sql. Before 033 is applied, as a DRY RUN:
--   python -I -X utf8 execution/dry_run_sql.py sql/033_bot_history_by_chat.sql execution/test_bot_history.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); g uuid; r jsonb;
begin
  insert into hotels (id, slug, name) values (h, 'hist-test', 'History Test'), (h2, 'hist-other', 'Other');
  -- a first-time guest: no guest record, two turns logged with the chat only
  insert into messages (hotel_id, chat_id, direction, text, created_at) values
    (h, 111, 'in', '1 December to 3 December', now() - interval '3 minutes'),
    (h, 111, 'out', 'Good news, a Studio Room is available. Would you like me to book it?', now() - interval '2 minutes'),
    (h, 222, 'in', 'someone else in another chat', now() - interval '1 minute'),
    (h2, 111, 'in', 'same chat id at another hotel', now() - interval '1 minute');
  r := bot_context(h, 111);
  assert jsonb_array_length(r->'history') = 2, 'a first-time guest''s conversation is remembered: ' || (r->'history')::text;
  assert r->'history'->0->>'text' like 'Good news%' and r->'history'->0->>'direction' = 'out', 'newest first: the question the bot just asked';
  assert not (r->'history')::text like '%someone else%' and not (r->'history')::text like '%another hotel%', 'only this chat at this hotel';

  -- an older guest whose early messages were logged before chat_id existed still gets them
  insert into guests (hotel_id, name, telegram_chat_id) values (h, 'Old Guest', 333) returning id into g;
  insert into messages (hotel_id, guest_id, direction, text, created_at) values (h, g, 'in', 'old message without chat', now() - interval '1 day');
  insert into messages (hotel_id, guest_id, chat_id, direction, text) values (h, g, 333, 'in', 'new message with chat');
  r := bot_context(h, 333);
  assert jsonb_array_length(r->'history') = 2, 'both the old and the new message: ' || (r->'history')::text;

  -- at most 6, newest first
  insert into messages (hotel_id, chat_id, direction, text, created_at) select h, 111, 'in', 'm' || i, now() + (i || ' seconds')::interval from generate_series(1, 10) i;
  r := bot_context(h, 111);
  assert jsonb_array_length(r->'history') = 6 and r->'history'->0->>'text' = 'm10', 'the last 6, newest first';
  raise exception 'ALL OK';
end $$;
