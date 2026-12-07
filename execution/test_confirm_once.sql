-- Checks for sql/039_confirm_once.sql. Run with:  python -I -X utf8 execution/dry_run_sql.py sql/039_confirm_once.sql execution/test_confirm_once.sql
-- Everything happens inside one block that ends by raising 'ALL OK', so nothing is kept.
do $$
declare
  h     uuid := '00000000-0000-4000-8000-000000000001';   -- BrightSide, the test hotel
  chat  bigint := 999000778;
  rt    text;
  d     date := current_date + 320;
  r     jsonb;
begin
  select name into rt from room_types where hotel_id = h and active order by total_rooms desc limit 1;

  assert telegram_confirm_booking(h, chat, 'Test Once', null, false, rt, d, d + 1)->>'reason' = 'handled', 'no draft, no booking';

  insert into booking_drafts (hotel_id, chat_id, guest_name, room_type, check_in, check_out) values (h, chat, 'Test Once', rt, d, d + 1);
  r := telegram_confirm_booking(h, chat, 'Test Once', null, false, rt, d, d + 2);
  assert r->>'reason' = 'changed', 'other dates than the draft: ' || r::text;
  assert exists (select 1 from booking_drafts where hotel_id = h and chat_id = chat), 'a refused confirm keeps the draft';

  r := telegram_confirm_booking(h, chat, 'Test Once', null, false, rt, d, d + 1);
  assert r->>'ok' = 'true', 'first confirm books: ' || r::text;
  r := telegram_confirm_booking(h, chat, 'Test Once', null, false, rt, d, d + 1);
  assert r->>'reason' = 'handled', 'second confirm books nothing: ' || r::text;
  assert (select count(*) from bookings b join guests g on g.id = b.guest_id where g.hotel_id = h and g.telegram_chat_id = chat) = 1, 'exactly one booking';

  assert not has_function_privilege('anon', 'telegram_confirm_booking(uuid,bigint,text,text,boolean,text,date,date)', 'execute'), 'anon cannot call it';
  assert not has_function_privilege('authenticated', 'telegram_confirm_booking(uuid,bigint,text,text,boolean,text,date,date)', 'execute'), 'staff cannot call it';

  raise exception 'ALL OK';
end
$$;
