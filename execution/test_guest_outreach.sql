-- Test for sql/061_guest_outreach.sql (needs 055 to 060). Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/061_guest_outreach.sql execution/test_guest_outreach.sql
do $$
declare
  h uuid := gen_random_uuid(); em text := 'desk-go@test.invalid'; t date := (now() at time zone 'Africa/Lagos')::date;
  r jsonb; b uuid; v jsonb; ids uuid[]; n int; denied boolean; oid bigint; hr int;
  gnew uuid := gen_random_uuid(); glinked uuid := gen_random_uuid(); gnone uuid := gen_random_uuid();
begin
  insert into hotels (id, slug, name, bot_username) values (h, 'go-a', 'GO Hotel', 'GoHotelBot');
  insert into staff_users (email, name, role, hotel_id) values (em, 'Tolani', 'manager', h);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 20, 20000);
  insert into guests (id, hotel_id, name, phone, telegram_chat_id) values (gnew, h, 'New Walkin', '0803 111 0000', null), (glinked, h, 'On Telegram', '08032220000', 42), (gnone, h, 'No Phone', null, null);
  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);

  assert phone_key('0803 111 0000') = '8031110000' and phone_key('+234 803 111 0000') = '8031110000' and phone_key('123') is null and phone_key(null) is null, 'phone key';

  -- OFF by default: nothing is queued
  r := staff_create_booking(h, 'New Walkin', '0803 111 0000', 'Studio', t + 1, t + 2, 'walk-in', null, false, 0, null, gnew);
  assert (select count(*) from guest_outreach where hotel_id = h) = 0, 'off by default';

  insert into hotel_settings (hotel_id, key, value) values (h, 'GUEST_OUTREACH', 'on');

  -- a brand-new walk-in with a number is queued; one already on Telegram, one with no number, a Telegram or Booking.com booking are not
  r := staff_create_booking(h, 'New Walkin', '0803 111 0000', 'Studio', t + 1, t + 2, 'walk-in', null, false, 0, null, gnew);
  assert (select count(*) from guest_outreach where hotel_id = h and status = 'waiting') = 1, 'queued';
  r := staff_create_booking(h, 'On Telegram', '08032220000', 'Studio', t + 1, t + 2, 'walk-in', null, false, 0, null, glinked);
  r := staff_create_booking(h, 'No Phone', null, 'Studio', t + 1, t + 2, 'walk-in', null, false, 0, null, gnone);
  assert (select count(*) from guest_outreach where hotel_id = h) = 1, 'linked guest and no-number guest are not queued';
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, source) values (h, gnew, 'Studio', t + 5, t + 6, 'booking.com');
  assert (select count(*) from guest_outreach where hotel_id = h) = 1, 'booking.com: none; and the same number within 14 days: none';

  -- the same number is not messaged twice even through another booking
  r := staff_create_booking(h, 'New Walkin', '0803 111 0000', 'Studio', t + 9, t + 10, 'phone', null, false, 0, null, gnew);
  assert (select count(*) from guest_outreach where hotel_id = h) = 1, 'one message per number';

  -- no bot, no message
  update hotels set bot_username = null where id = h;
  insert into guests (id, hotel_id, name, phone) values (gen_random_uuid(), h, 'Other Person', '08033330000');
  r := staff_create_booking(h, 'Other Person', '08033330000', 'Studio', t + 1, t + 2, 'walk-in');
  assert (select count(*) from guest_outreach where hotel_id = h) = 1, 'no bot username: none';
  update hotels set bot_username = 'GoHotelBot' where id = h;

  -- the claim, at an hour when the hotel may send: force the hour with the time zone
  update hotels set timezone = (select name from pg_timezone_names where extract(hour from now() at time zone name) = 12 limit 1) where id = h;
  v := claim_guest_outreach(5);
  assert jsonb_array_length(v) = 1, 'one line claimed at midday: ' || v::text;
  assert v->0->>'bot' = 'GoHotelBot' and v->0->>'guest' = 'New Walkin' and v->0->>'hotel_name' = 'GO Hotel' and length(v->0->>'token') > 10 and jsonb_array_length(v->0->'rooms') = 1, 'claim carries what the message needs: ' || v::text;
  assert jsonb_array_length(claim_guest_outreach(5)) = 0, 'a claimed line is not handed out again for 5 minutes';
  oid := (v->0->>'id')::bigint;

  -- retry then final: three tries end as failed
  perform finish_guest_outreach(oid, 'retry', 'flood');
  assert (select status from guest_outreach where id = oid) = 'waiting', 'retry puts it back';
  update guest_outreach set claimed_at = now() - interval '10 minutes', tries = 3 where id = oid;
  perform finish_guest_outreach(oid, 'retry', 'flood');
  assert (select status from guest_outreach where id = oid) = 'failed', 'after three tries it is failed';

  -- sent: counts toward the daily cap
  update guest_outreach set status = 'waiting', tries = 0, claimed_at = null where id = oid;
  perform finish_guest_outreach(oid, 'sent', null);
  assert (select status from guest_outreach where id = oid) = 'sent' and (select sent_at from guest_outreach where id = oid) is not null, 'sent';
  perform finish_guest_outreach(oid, 'failed', 'x');
  assert (select status from guest_outreach where id = oid) = 'sent', 'a final line is not changed';

  -- the daily cap: with a cap of 1 and one already sent today, the next line waits until tomorrow
  insert into hotel_settings (hotel_id, key, value) values (h, 'GUEST_OUTREACH_DAILY', '1');
  insert into guests (id, hotel_id, name, phone) values (gen_random_uuid(), h, 'Capped Guest', '08034440000');
  r := staff_create_booking(h, 'Capped Guest', '08034440000', 'Studio', t + 1, t + 2, 'walk-in');
  assert (select count(*) from guest_outreach where hotel_id = h and status = 'waiting') = 1, 'queued but...';
  assert jsonb_array_length(claim_guest_outreach(5)) = 0, 'the daily cap holds it back';
  update hotel_settings set value = '5' where hotel_id = h and key = 'GUEST_OUTREACH_DAILY';
  assert jsonb_array_length(claim_guest_outreach(5)) = 1, 'a higher cap lets it go';

  -- night time: nothing is handed out between 22:00 and 07:00 hotel time
  update guest_outreach set claimed_at = null, tries = 0 where status = 'waiting';
  update hotels set timezone = (select name from pg_timezone_names where extract(hour from now() at time zone name) = 2 limit 1) where id = h;
  assert jsonb_array_length(claim_guest_outreach(5)) = 0, 'not at 2 a.m.';

  -- STOP: the number is never messaged again, and a waiting line for it is closed
  update hotels set timezone = (select name from pg_timezone_names where extract(hour from now() at time zone name) = 12 limit 1) where id = h;
  select id into oid from guest_outreach where hotel_id = h and status = 'waiting' limit 1;
  assert optout_guest_outreach(oid), 'stop recorded';
  v := claim_guest_outreach(5);
  assert jsonb_array_length(v) = 0 and (select status from guest_outreach where id = oid) = 'opted_out', 'stopped lines are closed: ' || v::text || ' status ' || (select status from guest_outreach where id = oid) || ' key ' || (select phone_key from guest_outreach where id = oid) || ' opt ' || (select count(*) from guest_optouts)::text;
  delete from guest_outreach where hotel_id = h;
  r := staff_create_booking(h, 'Capped Guest', '08034440000', 'Studio', t + 20, t + 21, 'walk-in');
  assert (select count(*) from guest_outreach where hotel_id = h) = 0, 'after STOP: never queued again';

  -- a guest who opens the bot before the program gets to them is skipped; a cancelled booking too
  r := staff_create_booking(h, 'Walk Two', '08035550000', 'Studio', t + 1, t + 2, 'walk-in');
  oid := (select id from guest_outreach where hotel_id = h and status = 'waiting');
  update guests set telegram_chat_id = 99 where id = (select guest_id from guest_outreach where id = oid);
  perform claim_guest_outreach(5);
  assert (select status from guest_outreach where id = oid) = 'skipped', 'on Telegram by now: skipped';

  -- nobody but the service can use any of it
  assert not has_function_privilege('anon', 'claim_guest_outreach(int)', 'execute') and not has_function_privilege('authenticated', 'claim_guest_outreach(int)', 'execute')
     and not has_function_privilege('authenticated', 'optout_guest_outreach(bigint)', 'execute') and not has_function_privilege('authenticated', 'finish_guest_outreach(bigint,text,text)', 'execute'), 'private';
  set local role authenticated;
  begin perform 1 from guest_outreach limit 1; denied := false; exception when insufficient_privilege then denied := true; end;
  reset role;
  assert denied, 'tables are not readable by staff logins';

  raise exception 'ALL OK';
end $$;
