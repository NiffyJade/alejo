-- Test for sql/032_room_types_editor.sql. Before 032 is applied, as a DRY RUN with the migration:
--   python -I -X utf8 execution/dry_run_sql.py sql/032_room_types_editor.sql execution/test_room_types.sql
-- After it is applied:  python -I -X utf8 execution/supabase_admin.py sql execution/test_room_types.sql
-- Everything is rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK  (anything else names the failed check).
do $$
declare
  h uuid := gen_random_uuid(); h2 uuid := gen_random_uuid(); t date; g uuid; b1 uuid; r jsonb; ok boolean;
begin
  insert into hotels (id, slug, name) values (h, 'rt-test', 'Room Types Test'), (h2, 'rt-other', 'Other Hotel');
  t := (now() at time zone hotel_tz(h))::date;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 4, 10000), (h2, 'Standard', 9, 99999);
  insert into staff_users (hotel_id, email, name, role) values
    (h, 'rt.manager@test.invalid', 'M', 'manager'), (h, 'rt.staff@test.invalid', 'S', 'staff'), (h2, 'rt.other@test.invalid', 'O', 'owner');
  insert into guests (hotel_id, name) values (h, 'Guest') returning id into g;
  -- two Standard rooms booked for tonight and tomorrow, one blocked the night after; a Booking.com count and a bot draft by name
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, g, 'Standard', t, t + 2, 'booked') returning id into b1;
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out, status) values (h, g, 'Standard', t, t + 2, 'booked');
  insert into room_blocks (hotel_id, room_type, rooms, start_date, end_date, reason) values (h, 'Standard', 1, t + 2, t + 3, 'paint');
  insert into ota_counts (hotel_id, room_type, night, rooms) values (h, 'Standard', t, 2);
  insert into booking_drafts (hotel_id, chat_id, room_type) values (h, 424242, 'Standard');

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.manager@test.invalid', 'role', 'authenticated')::text, true);

  -- add a new room type
  r := manager_save_room_type(h, null, '  Deluxe Double ', 3, 25000, 'Bigger room with a desk');
  assert (r->>'ok')::boolean and r->>'name' = 'Deluxe Double', 'added, name trimmed: ' || r::text;
  assert (select total_rooms = 3 and nightly_rate = 25000 and description = 'Bigger room with a desk' and active and updated_by = 'rt.manager@test.invalid'
          from room_types where hotel_id = h and name = 'Deluxe Double'), 'saved as given, with who changed it';
  -- the same name again (any case) is refused; another hotel's names do not count
  assert manager_save_room_type(h, null, 'deluxe double', 1, 1)->>'reason' = 'room_name_taken', 'duplicate name refused';
  assert manager_save_room_type(h, null, '', 1, 1)->>'reason' = 'room_name', 'empty name refused';
  assert manager_save_room_type(h, null, 'X', -1, 1)->>'reason' = 'room_count', 'negative rooms refused';
  assert manager_save_room_type(h, null, 'X', 1, -5)->>'reason' = 'room_price', 'negative price refused';

  -- fewer rooms than already booked on a coming night: refused, and the night is named
  r := manager_save_room_type(h, 'Standard', 'Standard', 1, 10000);
  assert r->>'reason' = 'below_booked' and (r->>'used')::int = 2 and (r->>'night')::date = t, 'cannot go below the 2 booked tonight: ' || r::text;
  assert (manager_save_room_type(h, 'Standard', 'Standard', 2, 10000)->>'ok')::boolean, 'exactly what is booked is fine';

  -- a price change on its own: the existing booking keeps the price it was sold at
  assert (manager_save_room_type(h, 'Standard', 'Standard', 4, 11000)->>'ok')::boolean, 'price changed';
  reset role;
  assert (select nightly_rate from bookings where id = b1) = 10000, 'a price change does not re-price existing bookings';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.manager@test.invalid', 'role', 'authenticated')::text, true);

  -- rename and change the price: everything follows the new name, and the existing booking keeps its price
  r := manager_save_room_type(h, 'Standard', 'Classic Room', 6, 12000, null);
  assert (r->>'ok')::boolean and (r->>'renamed')::boolean, 'renamed: ' || r::text;
  reset role;
  assert not exists (select 1 from room_types where hotel_id = h and name = 'Standard'), 'old name gone';
  assert (select count(*) from bookings where hotel_id = h and room_type = 'Classic Room') = 2, 'bookings moved to the new name';
  assert (select nightly_rate from bookings where id = b1) = 10000, 'a booking keeps the price it was sold at';
  assert exists (select 1 from room_blocks where hotel_id = h and room_type = 'Classic Room'), 'blocked rooms moved';
  assert exists (select 1 from ota_counts where hotel_id = h and room_type = 'Classic Room'), 'Booking.com counts moved';
  assert exists (select 1 from booking_drafts where hotel_id = h and room_type = 'Classic Room'), 'the bot''s half-finished booking moved';
  assert (select total_rooms = 6 and nightly_rate = 12000 from room_types where hotel_id = h and name = 'Classic Room'), 'new count and price';
  assert (select name from room_types where hotel_id = h2) = 'Standard', 'the other hotel''s Standard is untouched';
  -- a booking made after the change takes the new price
  insert into bookings (hotel_id, guest_id, room_type, check_in, check_out) values (h, g, 'Classic Room', t + 5, t + 6);
  assert (select nightly_rate from bookings where hotel_id = h and check_in = t + 5) = 12000, 'new bookings take the new price';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.manager@test.invalid', 'role', 'authenticated')::text, true);

  -- switch off and on
  assert (manager_save_room_type(h, 'Classic Room', 'Classic Room', 6, 12000, null, false)->>'ok')::boolean, 'switched off';
  reset role;
  assert not (select active from room_types where hotel_id = h and name = 'Classic Room'), 'off';
  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.manager@test.invalid', 'role', 'authenticated')::text, true);

  -- remove: refused while it has bookings; a never-used type goes
  assert manager_remove_room_type(h, 'Classic Room')->>'reason' = 'in_use', 'a used room type cannot be removed';
  assert (manager_remove_room_type(h, 'Deluxe Double')->>'ok')::boolean, 'an unused room type is removed';
  reset role;
  assert not exists (select 1 from room_types where hotel_id = h and name = 'Deluxe Double'), 'gone';
  set local role authenticated;

  -- front-desk staff cannot change rooms; another hotel's owner cannot touch this hotel
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.staff@test.invalid', 'role', 'authenticated')::text, true);
  ok := false; begin perform manager_save_room_type(h, null, 'Sneaky', 1, 1); exception when others then ok := sqlerrm like '%Only a manager%'; end;
  assert ok, 'staff cannot add rooms';
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.other@test.invalid', 'role', 'authenticated')::text, true);
  ok := false; begin perform manager_save_room_type(h, 'Classic Room', 'Mine', 1, 1); exception when others then ok := sqlerrm like '%Only a manager%'; end;
  assert ok, 'another hotel''s owner cannot change this hotel';
  ok := false; begin perform manager_remove_room_type(h, 'Classic Room'); exception when others then ok := sqlerrm like '%Only a manager%'; end;
  assert ok, 'nor remove its rooms';
  -- and the table itself stays read-only for the dashboard
  perform set_config('request.jwt.claims', json_build_object('email', 'rt.manager@test.invalid', 'role', 'authenticated')::text, true);
  ok := true; begin update room_types set total_rooms = 99 where hotel_id = h; exception when insufficient_privilege then ok := true; end;
  reset role;
  assert (select total_rooms from room_types where hotel_id = h and name = 'Classic Room') = 6, 'a direct write from the dashboard changes nothing';
  raise exception 'ALL OK';
end $$;
