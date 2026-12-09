-- Test for sql/050_phone_booking_spoken_name.sql and sql/051_clean_person_name.sql (051 replaces the function again, so use it for the full test).
-- Dry run (nothing is applied, all rolled back):
--   python -I -X utf8 execution/dry_run_sql.py sql/051_clean_person_name.sql execution/test_phone_name.sql
-- Pass = ERROR: P0001: ALL OK.   Without 051 (pass sql/050_phone_booking_spoken_name.sql) the capitals checks at the end fail.
do $$
declare
  h uuid := gen_random_uuid(); r jsonb; g uuid; ci date; co date; nm text; nt text;
begin
  insert into hotels (id, slug, name) values (h, 'phone-name-test', 'Phone Name Test');
  ci := (now() at time zone hotel_tz(h))::date + 5; co := ci + 1;
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 5, 40000);

  -- a guest already on file with this number
  insert into guests (hotel_id, name, phone, notes) values (h, 'Oluwanifemi Adefisayo', '+2348108369009', null) returning id into g;

  -- the caller gives a different name: the booking shows what the caller said, on the same guest record
  r := phone_book_room(h, 'Oluwaseun Adebayo', '08108369009', null, 'Standard', ci, co);
  assert (r->>'ok')::boolean, 'booked: ' || r::text;
  select name, notes into nm, nt from guests where id = g;
  assert nm = 'Oluwaseun Adebayo', 'the caller''s name is used: ' || nm;
  assert nt like '%Oluwanifemi Adefisayo%', 'old name kept in the notes: ' || coalesce(nt, 'null');
  assert (select g2.name from bookings b join guests g2 on g2.id = b.guest_id where b.id = (r->>'booking_id')::uuid) = 'Oluwaseun Adebayo', 'booking shows the new name';
  assert (select count(*) from guests where hotel_id = h) = 1, 'still one guest for the number';
  assert (select count(*) from activity_log where hotel_id = h and action = 'guest_renamed') = 1, 'the rename is in the activity log';

  -- the same name again (different capitals and spacing) changes nothing and logs nothing
  r := phone_book_room(h, '  oluwaseun   ADEBAYO ', '+234 810 836 9009', null, 'Standard', ci + 3, co + 3);
  assert (r->>'ok')::boolean, 'second booking: ' || r::text;
  assert (select name from guests where id = g) = 'Oluwaseun Adebayo', 'name untouched';
  assert (select count(*) from activity_log where hotel_id = h and action = 'guest_renamed') = 1, 'no second log entry';
  assert (select count(*) from guests where hotel_id = h) = 1, 'still one guest';

  -- a new number still creates a guest with the spoken name
  r := phone_book_room(h, 'Chukwuemeka Obi', '08033334444', null, 'Standard', ci, co);
  assert (select name from guests where hotel_id = h and phone = '08033334444') = 'Chukwuemeka Obi', 'new caller';

  -- names in capitals or all lower case are stored with normal capitals; a name with mixed capitals is left as it is
  assert clean_person_name('OLUWASEUN Adebayo') = 'Oluwaseun Adebayo', 'caps word';
  assert clean_person_name('  chukwuemeka   OKONKWO ') = 'Chukwuemeka Okonkwo', 'lower and upper, spacing';
  assert clean_person_name('abdul-rahman bello') = 'Abdul-Rahman Bello', 'hyphen';
  assert clean_person_name('McDonald Obi') = 'McDonald Obi', 'mixed capitals kept';
  assert clean_person_name('   ') = '' and clean_person_name(null) = '', 'blank';
  r := phone_book_room(h, 'OLUWASEUN ADEBAYO', '08077776666', null, 'Standard', ci, co);
  assert (select name from guests where hotel_id = h and phone = '08077776666') = 'Oluwaseun Adebayo', 'new caller stored with normal capitals';
  r := phone_book_room(h, 'OLUWASEUN ADEBAYO', '08033334444', null, 'Standard', ci + 5, co + 5);
  assert (select name from guests where hotel_id = h and phone = '08033334444') = 'Oluwaseun Adebayo', 'a rename is stored with normal capitals';

  -- a blank name is still refused
  assert phone_book_room(h, '   ', '08011112222', null, 'Standard', ci, co)->>'reason' = 'details', 'blank name refused';

  raise exception 'ALL OK';
end $$;
