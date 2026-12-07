-- Test for sql/042_bank_transfer_reminder.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/042_bank_transfer_reminder.sql execution/test_bank_reminder.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); t date; r jsonb; d jsonb; first_id uuid; second_id uuid; denied boolean;
begin
  insert into hotels (id, slug, name) values (h, 'bank-test', 'Bank Test');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 9, 40000), (h, 'Suite', 2, 100000);
  insert into web_channels (hotel_id, room_map) values (h, '{"1": {"type": "Standard"}, "2": {"type": "Suite"}}');

  r := website_book(h, 'BANK-1', 'Ada Obi', '08030000001', null, t + 5, t + 7,
                    '[{"id":"1","qty":2},{"id":"2","qty":1}]', 'bank_transfer', null, null, 'https://x.test/p.png');
  assert (r->>'booked')::boolean, 'booked: ' || r::text;
  first_id := (r->'bookings'->0->>'id')::uuid;
  second_id := (r->'bookings'->1->>'id')::uuid;

  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'nothing to say in the first 3 hours';
  update web_bookings set created_at = now() - interval '4 hours' where hotel_id = h;
  d := bank_transfer_due(h)->'due';
  assert jsonb_array_length(d) = 1, 'due after 3 hours: ' || d::text;
  assert d->0->>'reference' = 'BANK-1' and d->0->>'name' = 'Ada Obi' and d->0->>'rooms' = '2 x Standard, 1 x Suite'
     and (d->0->>'amount')::numeric = 360000 and (d->0->>'number')::int = 1 and (d->0->>'hours')::int = 4
     and d->0->>'proof' = 'https://x.test/p.png' and d->0->>'check_in' = (t + 5)::text, 'what staff are told: ' || d::text;

  -- a discount is taken off the amount to look for
  update bookings set discount_percent = 10 where id = first_id;
  assert (bank_transfer_due(h)->'due'->0->>'amount')::numeric = 352000, 'discounted amount';

  -- sent: quiet for a day, then again, three times in all
  assert bank_transfer_mark(h, '["BANK-1"]') = 1, 'marked';
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'not again the same day';
  update web_bookings set reminded_at = now() - interval '24 hours' where hotel_id = h;
  assert (bank_transfer_due(h)->'due'->0->>'number')::int = 2, 'the second, next day';
  update web_bookings set remind_count = 3, reminded_at = now() - interval '24 hours' where hotel_id = h;
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'no fourth reminder';
  update web_bookings set remind_count = 0, reminded_at = null where hotel_id = h;

  -- money recorded on any one room: done. Taken back (refunded): due again
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, second_id, 360000, 'transfer');
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'a recorded payment stops it';
  insert into booking_payments (hotel_id, booking_id, amount, method) values (h, second_id, -360000, 'transfer');
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 1, 'nothing left on record';

  -- cancelled rooms drop out; all cancelled means nothing to chase
  update bookings set status = 'cancelled', cancelled_at = now() where hotel_id = h and room_type = 'Suite';
  assert bank_transfer_due(h)->'due'->0->>'rooms' = '2 x Standard', 'only the rooms still on';
  update bookings set status = 'cancelled', cancelled_at = now() where hotel_id = h;
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'cancelled';
  update bookings set status = 'booked', cancelled_at = null where hotel_id = h;

  -- online payments are chased too; an unstated method and a booking that was never entered are not
  perform website_book(h, 'FLW-2', 'Bola', '08030000002', null, t + 9, t + 10, '[{"id":"1","qty":1}]', 'flutterwave');
  perform website_book(h, 'NONE-4', 'Dayo', '08030000004', null, t + 9, t + 10, '[{"id":"1","qty":1}]', 'cash');
  perform website_book(h, 'BANK-3', 'Chi', '08030000003', null, t + 9, t + 10, '[{"id":"77","qty":1}]', 'bank_transfer');
  update web_bookings set created_at = now() - interval '5 hours' where hotel_id = h;
  d := bank_transfer_due(h)->'due';
  assert jsonb_array_length(d) = 2 and (select string_agg((x->>'pay') || ':' || (x->>'reference'), ' ' order by x->>'reference') from jsonb_array_elements(d) x)
         = 'bank_transfer:BANK-1 flutterwave:FLW-2', 'the entered transfer and online payment: ' || d::text;
  perform bank_transfer_mark(h, '["FLW-2"]');                  -- from here on, follow the transfer alone

  -- the hotel's own waiting time, and off
  insert into hotel_settings (hotel_id, key, value) values (h, 'BANK_REMINDER_HOURS', '6');
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'waits 6 hours';
  update hotel_settings set value = '0' where hotel_id = h and key = 'BANK_REMINDER_HOURS';
  update web_bookings set created_at = now() - interval '30 hours' where hotel_id = h;
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 0, 'switched off';
  update hotel_settings set value = 'soon' where hotel_id = h and key = 'BANK_REMINDER_HOURS';
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 1, 'unreadable means 3';

  -- another hotel sees nothing and can mark nothing here
  assert jsonb_array_length(bank_transfer_due(gen_random_uuid())->'due') = 0, 'scoped';
  assert bank_transfer_mark(gen_random_uuid(), '["BANK-1"]') = 0, 'scoped mark';

  -- what the scheduler's own role may do
  set local role service_role;
  assert jsonb_array_length(bank_transfer_due(h)->'due') = 1 and bank_transfer_mark(h, '["BANK-1"]') = 1, 'the service role can use both';
  reset role;
  set local role authenticated;
  denied := false;
  begin perform bank_transfer_due(h); exception when insufficient_privilege then denied := true; end;
  assert denied, 'a staff login cannot call it';
  reset role;

  raise exception 'ALL OK';
end
$$;
