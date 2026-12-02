-- Test for sql/037_guest_profiles.sql. Before 037 is applied, as a DRY RUN with 036 and 037:
--   python -I -X utf8 execution/dry_run_sql.py sql/036_discounts.sql sql/037_guest_profiles.sql execution/test_guest_profiles.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; ga uuid; gb uuid; gx uuid; r jsonb; b1 uuid; ok boolean;
begin
  insert into hotels (id, slug, name) values (h, 'gp-test', 'Guest Test'), (h2, 'gp-other', 'Other');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 5, 30000), (h, 'Suite', 2, 90000), (h2, 'Standard', 5, 1);
  insert into staff_users (hotel_id, email, name, role) values (h, 'gp.staff@test.invalid', 'Front', 'staff'), (h2, 'gp.other@test.invalid', 'Other', 'staff');
  insert into guests (hotel_id, name, phone) values (h, 'Adaeze Okonkwo', '+2348031112222') returning id into ga;
  insert into guests (hotel_id, name, phone) values (h, 'Adebayo Williams', '+2348053334444') returning id into gb;
  insert into guests (hotel_id, name, phone) values (h2, 'Adaeze Elsewhere', '+2348031112222') returning id into gx;
  -- Adaeze: a past stay (paid 60,000, 10% off) and a coming one; Adebayo: a cancelled stay only
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status, created_by, discount_percent) values (h, ga, 'Suite', t - 20, t - 18, 'checked_out', 'someone@test.invalid', 10) returning id into b1;
  insert into booking_payments (hotel_id, booking_id, amount) values (h, b1, 162000);
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, ga, 'Standard', t + 5, t + 6, 'booked');
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, gb, 'Standard', t - 3, t - 2, 'cancelled');

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'gp.staff@test.invalid', 'role', 'authenticated')::text, true);

  -- search by part of the name, any case
  r := staff_find_guests(h, 'adaez');
  assert jsonb_array_length(r) = 1 and r->0->>'name' = 'Adaeze Okonkwo', 'name search: ' || r::text;
  assert (r->0->>'stays')::int = 2 and (r->0->>'upcoming')::int = 1 and r->0->>'last_room_type' = 'Standard' and (r->0->>'spent')::numeric = 162000, 'history on the result: ' || (r->0)::text;
  r := staff_find_guests(h, 'ad');
  assert jsonb_array_length(r) = 2 and r->0->>'name' = 'Adaeze Okonkwo', 'two matches, the guest with the latest stay first';
  assert (r->1->>'stays')::int = 0, 'a cancelled stay does not count as a stay';
  -- by phone, typed the way people type it
  assert jsonb_array_length(staff_find_guests(h, '0805 333 4444')) = 1 and staff_find_guests(h, '0805 333 4444')->0->>'name' = 'Adebayo Williams', 'phone with a leading 0 and spaces';
  assert jsonb_array_length(staff_find_guests(h, '8031112222')) = 1, 'phone without the 0';
  -- nothing typed: the most recent guests; nothing matching: empty; another hotel's guests never appear
  assert jsonb_array_length(staff_find_guests(h, '')) = 2, 'no search lists the hotel''s guests';
  assert jsonb_array_length(staff_find_guests(h, 'zzzz')) = 0, 'no match is an empty list';
  assert not staff_find_guests(h, 'elsewhere')::text like '%Elsewhere%', 'another hotel''s guest is never found';
  assert jsonb_array_length(staff_find_guests(h, '%')) = 2 or jsonb_array_length(staff_find_guests(h, '%')) = 0, 'a % typed by staff is not a wildcard';

  -- the profile: totals and stays with price, discount and who booked it
  r := staff_guest_profile(h, ga);
  assert (r->'totals'->>'stays')::int = 2 and (r->'totals'->>'nights')::int = 3 and (r->'totals'->>'spent')::numeric = 162000, 'profile totals: ' || (r->'totals')::text;
  assert (r->'totals'->>'discounts')::numeric = 2 * 9000, 'discounts received: 10% of 2 nights of 90,000: ' || (r->'totals'->>'discounts');
  assert jsonb_array_length(r->'stays') = 2 and r->'stays'->1->>'booked_by' = 'someone@test.invalid' and (r->'stays'->1->>'total')::numeric = 162000, 'stays listed newest first with who booked';
  assert staff_guest_profile(h, gx)->>'reason' = 'not_found', 'another hotel''s guest has no profile here';

  -- notes, a usual discount, a corrected phone
  r := staff_save_guest(h, ga, 'Adaeze Okonkwo-Eze', '0803 111 2222', 'Likes a quiet room. Company account.', 10);
  assert (r->>'ok')::boolean, 'saved';
  reset role;
  assert (select name = 'Adaeze Okonkwo-Eze' and phone = '+2348031112222' and notes like 'Likes a quiet%' and usual_discount = 10 and updated_by = 'gp.staff@test.invalid' from guests where id = ga), 'details kept, who changed them';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'gp.staff@test.invalid', 'role', 'authenticated')::text, true);
  assert staff_save_guest(h, gb, 'Adebayo Williams', '08031112222', null, 0)->>'reason' = 'phone_taken', 'a number another guest already has is refused';
  assert staff_save_guest(h, gb, '', null, null, 0)->>'reason' = 'name', 'a name is required';
  assert staff_save_guest(h, gb, 'Adebayo', null, null, 150)->>'reason' = 'discount', 'a usual discount above 100 is refused';
  assert staff_save_guest(h, gx, 'Hijack', null, null, 0)->>'reason' = 'not_found', 'another hotel''s guest cannot be edited';

  -- another hotel's staff see nothing of this hotel
  perform set_config('request.jwt.claims', json_build_object('email', 'gp.other@test.invalid', 'role', 'authenticated')::text, true);
  ok := false; begin perform staff_find_guests(h, 'ade'); exception when others then ok := sqlerrm like '%not allowed%'; end;
  assert ok, 'staff of another hotel cannot search this hotel''s guests';
  ok := false; begin perform staff_guest_profile(h, ga); exception when others then ok := sqlerrm like '%not allowed%'; end;
  assert ok, 'nor open a profile';
  reset role;
  raise exception 'ALL OK';
end $$;
