-- Test for sql/063_desk_checkin.sql and sql/068_desk_dates.sql. Dry run (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/063_desk_checkin.sql sql/068_desk_dates.sql sql/070_desk_discount.sql execution/test_desk_checkin.sql
-- Rolled back at the end: a PASS prints "PASS: ALL OK".
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); mgr text := 'mgr-desk@test.invalid'; desk text := 'desk-desk@test.invalid';
  other text := 'other-desk@test.invalid';
  t date := (now() at time zone 'Africa/Lagos')::date; r jsonb; q jsonb; one uuid; two uuid; three uuid; n int;
  as_desk text; as_mgr text; as_other text;
  studio jsonb := '[{"type":"Studio","qty":1}]';
begin
  insert into hotels (id, slug, name) values (h, 'desk-a-test', 'Desk A'), (h2, 'desk-b-test', 'Desk B');
  insert into staff_users (email, name, role, hotel_id) values (desk, 'Tolani', 'staff', h), (mgr, 'Ada', 'manager', h), (other, 'Obi', 'owner', h2);
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Studio', 3, 20000), (h, 'Suite', 1, 50000);
  as_desk := json_build_object('email', desk, 'role', 'authenticated')::text;
  as_mgr := json_build_object('email', mgr, 'role', 'authenticated')::text;
  as_other := json_build_object('email', other, 'role', 'authenticated')::text;
  perform set_config('request.headers', '{"x-forwarded-for":"203.0.113.7"}', true);

  -- off until a manager switches it on
  assert desk_form('desk-a-test')->>'reason' = 'closed', 'off by default';
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', studio, 1)->>'reason' = 'closed', 'no submit while off';
  perform set_config('request.jwt.claims', as_desk, true);
  begin perform staff_desk_switch(h, true); raise exception 'front desk switched it'; exception when insufficient_privilege then null; end;
  perform set_config('request.jwt.claims', as_other, true);
  begin perform staff_desk_switch(h, true); raise exception 'another hotel switched it'; exception when insufficient_privilege then null; end;
  perform set_config('request.jwt.claims', as_mgr, true);
  perform staff_desk_switch(h, true);
  perform set_config('request.jwt.claims', '', true);

  r := desk_form('desk-a-test', 2);
  assert r->>'ok' = 'true' and jsonb_array_length(r->'rooms') = 2 and r->'rooms'->0->>'type' = 'Studio' and r->'rooms'->0->>'free' = '3', 'rooms and prices: ' || r::text;
  assert desk_form('desk-b-test')->>'reason' = 'closed', 'the other hotel stays off';

  -- what the guest types is checked
  assert desk_submit('desk-a-test', 'token-0001', 'A', '08031111111', studio, 1)->>'reason' = 'name', 'name';
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '123', studio, 1)->>'reason' = 'phone', 'phone';
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', studio, 0)->>'reason' = 'nights', 'nights';
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', '[{"type":"Palace","qty":1}]', 1)->>'reason' = 'rooms', 'room type';
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', '[{"type":"Studio","qty":0}]', 1)->>'reason' = 'rooms', 'no room';
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', '[{"type":"Suite","qty":2}]', 1)->>'reason' = 'sold_out', 'more than there are';

  -- sending books nothing; sending again changes the same line
  r := desk_submit('desk-a-test', 'token-0001', 'Ada  Obi', '08031111111', studio, 1, 'cash', 'Late arrival');
  assert r->>'ok' = 'true' and r->>'no' = '1', 'first in line: ' || r::text;
  r := desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', studio, 2, 'pos');
  assert r->>'no' = '1' and (select count(*) from desk_requests where hotel_id = h) = 1, 'same form, same line';
  assert (select count(*) from bookings where hotel_id = h) = 0, 'nothing booked yet';
  assert desk_submit('desk-a-test', 'token-0002', 'Big Company', '08032222222', '[{"type":"Studio","qty":1},{"type":"Suite","qty":1}]', 3)->>'no' = '2', 'second';
  assert desk_submit('desk-a-test', 'token-0003', 'Prank Person', '08033333333', studio, 1)->>'no' = '3', 'third';

  -- the dashboard: own staff only
  perform set_config('request.jwt.claims', as_other, true);
  begin perform staff_desk_list(h); raise exception 'another hotel read the queue'; exception when insufficient_privilege then null; end;
  perform set_config('request.jwt.claims', as_desk, true);
  q := staff_desk_list(h);
  assert q->>'on' = 'true' and q->>'can_switch' = 'false' and jsonb_array_length(q->'waiting') = 3, 'queue: ' || q::text;
  assert q->'waiting'->0->>'nights' = '2' and (q->'waiting'->0->'rooms'->0->>'rate')::numeric = 20000, 'the line as last sent: ' || (q->'waiting'->0)::text;
  one := (q->'waiting'->0->>'id')::uuid; two := (q->'waiting'->1->>'id')::uuid; three := (q->'waiting'->2->>'id')::uuid;

  -- another hotel cannot act on it
  perform set_config('request.jwt.claims', as_other, true);
  begin perform staff_desk_check_in(one, studio, 2); raise exception 'another hotel checked in'; exception when insufficient_privilege then null; end;
  begin perform staff_desk_remove(one); raise exception 'another hotel removed'; exception when insufficient_privilege then null; end;

  -- take payment and check in: one booking, checked in, paid, and the line is finished
  perform set_config('request.jwt.claims', as_desk, true);
  r := staff_desk_check_in(one, studio, 2, 40000, 'cash', '101', true);
  assert r->>'ok' = 'true', 'checked in: ' || r::text;
  assert (select status = 'checked_in' and source = 'walk-in' and room_number = '101' and check_in = t and check_out = t + 2
            from bookings where id = (r->>'booking_id')::uuid), 'the booking';
  assert (select sum(amount) from booking_payments where booking_id = (r->>'booking_id')::uuid) = 40000, 'the money';
  assert (select status = 'done' and handled_by = desk and booking_id = (r->>'booking_id')::uuid from desk_requests where id = one), 'line done';
  assert staff_desk_check_in(one, studio, 2)->>'reason' = 'desk_gone', 'never twice';
  assert staff_desk_remove(one)->>'reason' = 'desk_gone', 'a finished line cannot be removed';

  -- two rooms of different types go through the group booking
  r := staff_desk_check_in(two, '[{"type":"Studio","qty":1},{"type":"Suite","qty":1}]', 3, 210000, 'transfer', null, true);
  assert r->>'ok' = 'true' and (r->>'rooms')::int = 2, 'group: ' || r::text;
  assert (select count(*) from bookings where hotel_id = h and status = 'checked_in') = 3, 'three rooms in';
  assert (select sum(amount) from booking_payments p join bookings b on b.id = p.booking_id where b.hotel_id = h) = 250000, 'all the money';

  -- a refusal leaves the line waiting
  r := staff_desk_check_in(three, '[{"type":"Suite","qty":1}]', 1);
  assert r->>'reason' = 'sold_out' and (select status from desk_requests where id = three) = 'waiting', 'sold out keeps it: ' || r::text;
  perform staff_desk_remove(three);
  assert jsonb_array_length(staff_desk_list(h)->'waiting') = 0, 'queue empty';

  -- a guest whose line is already handled is told so, and a phone already on file is pointed out
  perform set_config('request.jwt.claims', '', true);
  assert desk_submit('desk-a-test', 'token-0001', 'Ada Obi', '08031111111', studio, 1)->>'handled' = 'true', 'already handled';
  assert desk_submit('desk-a-test', 'token-0004', 'Someone Else', '08031111111', studio, 1)->>'ok' = 'true', 'sent';
  perform set_config('request.jwt.claims', as_desk, true);
  assert staff_desk_list(h)->'waiting'->0->>'known' = 'Ada Obi', 'on file';

  -- one address cannot flood it
  perform set_config('request.jwt.claims', '', true);
  for n in 1 .. 70 loop
    r := desk_submit('desk-a-test', 'flood-' || n || '-token', 'Flood ' || n, '0803444' || lpad(n::text, 4, '0'), studio, 1);
    exit when r->>'ok' = 'false';
  end loop;
  assert r->>'reason' = 'busy', 'rate limit: ' || r::text;

  -- the public can call the two form functions and nothing else
  assert has_function_privilege('anon', 'desk_form(text,integer,date,date)', 'execute'), 'anon form';
  assert not has_function_privilege('anon', 'staff_desk_list(uuid)', 'execute'), 'anon cannot list';
  assert not has_function_privilege('anon', 'staff_desk_check_in(uuid,jsonb,integer,numeric,text,text,boolean,date,text)', 'execute'), 'anon cannot check in';
  assert not has_table_privilege('anon', 'desk_requests', 'select'), 'anon cannot read the table';
  assert not has_table_privilege('authenticated', 'desk_requests', 'select'), 'nor can a signed-in browser directly';

  -- check-in and check-out days (sql/068)
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.headers', '{"x-forwarded-for":"203.0.113.99"}', true);
  r := desk_form('desk-a-test', 1, t + 5, t + 8);
  assert r->>'check_in' = (t + 5)::text and r->>'check_out' = (t + 8)::text and (r->>'nights')::int = 3 and r->>'today' = t::text, 'form dates: ' || r::text;
  r := desk_form('desk-a-test', 1, t - 3, t - 1);
  assert r->>'check_in' = t::text and r->>'check_out' = (t + 1)::text, 'a past day is moved to today: ' || r::text;
  r := desk_form('desk-a-test', 1, t + 1, t + 99);
  assert (r->>'nights')::int = 30, 'at most 30 nights: ' || r::text;
  r := desk_form('desk-a-test');
  assert r->>'check_in' = t::text and (r->>'nights')::int = 1, 'no dates still means tonight';
  -- the Suite (1 room) is taken from t+5 to t+8 by a booking, so it is full on those days and free before
  insert into guests (hotel_id, name, phone) values (h, 'Block', '08090000000');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, source)
  select h, id, 'Suite', t + 5, t + 7, 'booked', 'walk-in' from guests where hotel_id = h and name = 'Block';
  assert (select (x->>'free')::int from jsonb_array_elements(desk_form('desk-a-test', 1, t + 5, t + 8)->'rooms') x where x->>'type' = 'Suite') = 0, 'full on those days';
  assert (select (x->>'free')::int from jsonb_array_elements(desk_form('desk-a-test', 1, t + 7, t + 9)->'rooms') x where x->>'type' = 'Suite') = 1, 'free the day it leaves';
  assert desk_submit('desk-a-test', 'token-d001', 'Dee Guest', '08035555555', '[{"type":"Suite","qty":1}]', 1, null, null, t + 6, t + 9)->>'reason' = 'sold_out', 'sold out on the chosen days';
  assert desk_submit('desk-a-test', 'token-d001', 'Dee Guest', '08035555555', studio, 1, null, null, t - 1, t + 1)->>'reason' = 'dates', 'not in the past';
  assert desk_submit('desk-a-test', 'token-d001', 'Dee Guest', '08035555555', studio, 1, null, null, t + 61, t + 63)->>'reason' = 'dates', 'not more than 60 days ahead';
  assert desk_submit('desk-a-test', 'token-d001', 'Dee Guest', '08035555555', studio, 1, null, null, t + 2, t + 2)->>'reason' = 'nights', 'leaves after arriving';
  assert desk_submit('desk-a-test', 'token-d001', 'Dee Guest', '08035555555', studio, 1, null, null, t + 2, t + 40)->>'reason' = 'nights', 'at most 30 nights';
  r := desk_submit('desk-a-test', 'token-d001', 'Dee Guest', '08035555555', studio, 1, 'cash', null, t + 6, t + 9);
  assert r->>'ok' = 'true', 'a later arrival is taken: ' || r::text;
  perform set_config('request.jwt.claims', as_desk, true);
  q := staff_desk_list(h);
  assert q->>'today' = t::text, 'the list says what day it is';
  assert (select count(*) from jsonb_array_elements(q->'waiting') w where w->>'name' = 'Dee Guest' and w->>'check_in' = (t + 6)::text and w->>'check_out' = (t + 9)::text and (w->>'nights')::int = 3) = 1, 'staff see both days: ' || q::text;
  -- a later arrival stays on the list even when the request is old
  update desk_requests set created_at = now() - interval '3 days' where token = 'token-d001';
  assert (select count(*) from jsonb_array_elements(staff_desk_list(h)->'waiting') w where w->>'name' = 'Dee Guest') = 1, 'kept until the day';
  -- staff book it for those days; never checked in early
  r := staff_desk_check_in((select id from desk_requests where token = 'token-d001'), studio, 3, 0, null, null, true, t + 6);
  assert r->>'ok' = 'true', 'booked for later: ' || r::text;
  assert (select status = 'booked' and check_in = t + 6 and check_out = t + 9 from bookings where id = (r->>'booking_id')::uuid), 'a later arrival is booked, not checked in';
  -- the same form sent again changes the same line, dates included
  perform set_config('request.jwt.claims', '', true);
  r := desk_submit('desk-a-test', 'token-d002', 'Eve Guest', '08036666666', studio, 1, null, null, t + 3, t + 4);
  r := desk_submit('desk-a-test', 'token-d002', 'Eve Guest', '08036666666', studio, 1, null, null, t + 3, t + 6);
  assert (select check_in = t + 3 and check_out = t + 6 and nights = 3 from desk_requests where token = 'token-d002'), 'edited dates';

  -- a discount or an agreed price when taking payment (sql/070)
  perform set_config('request.headers', '{"x-forwarded-for":"203.0.113.150"}', true);
  perform desk_submit('desk-a-test', 'token-p001', 'Price Guest', '08037777771', studio, 2, null, null, t + 20, t + 22);
  perform desk_submit('desk-a-test', 'token-p002', 'Percent Guest', '08037777772', studio, 2, null, null, t + 30, t + 32);
  perform desk_submit('desk-a-test', 'token-p003', 'Pair Guest', '08037777773', '[{"type":"Studio","qty":2}]', 2, null, null, t + 40, t + 42);
  perform set_config('request.jwt.claims', as_desk, true);
  one := (select id from desk_requests where token = 'token-p001');
  r := staff_desk_check_in(one, '[{"type":"Studio","qty":1,"price":25000}]', 2, 0, null, null, false, t + 20);
  assert r->>'reason' = 'price' and (select status from desk_requests where id = one) = 'waiting', 'never above the list price: ' || r::text;
  r := staff_desk_check_in(one, '[{"type":"Studio","qty":1,"price":17500}]', 2, 35000, 'cash', null, false, t + 20, 'Regular guest');
  assert r->>'ok' = 'true' and (r->>'total')::numeric = 35000, 'agreed price: ' || r::text;
  assert (select agreed_rate = 17500 and discount_reason = 'Regular guest' and discount_by = desk from bookings where id = (r->>'booking_id')::uuid), 'why and who';
  r := staff_desk_check_in((select id from desk_requests where token = 'token-p002'), '[{"type":"Studio","qty":1,"discount":10}]', 2, 0, null, null, false, t + 30);
  assert r->>'ok' = 'true' and (r->>'total')::numeric = 36000, 'percent off: ' || r::text;
  -- the front desk cap still holds here
  insert into hotel_settings (hotel_id, key, value) values (h, 'DISCOUNT_STAFF_MAX_PERCENT', '10');
  two := (select id from desk_requests where token = 'token-p003');
  r := staff_desk_check_in(two, '[{"type":"Studio","qty":2,"discount":25}]', 2, 0, null, null, false, t + 40);
  assert r->>'reason' = 'discount_limit' and (select status from desk_requests where id = two) = 'waiting', 'capped: ' || r::text;
  perform set_config('request.jwt.claims', as_mgr, true);
  r := staff_desk_check_in(two, '[{"type":"Studio","qty":2,"discount":25}]', 2, 60000, 'transfer', null, false, t + 40, 'Company rate');
  assert r->>'ok' = 'true' and (r->>'total')::numeric = 60000, 'two rooms, a manager: ' || r::text;
  assert (select count(*) = 2 and bool_and(discount_reason = 'Company rate') from bookings where hotel_id = h and check_in = t + 40), 'both rooms say why';

  raise exception 'ALL OK';
end $$;
