-- Test for sql/041_hotel_photos.sql. Dry run with the migration (nothing is applied):
--   python -I -X utf8 execution/dry_run_sql.py sql/041_hotel_photos.sql execution/test_photos.sql
-- Rolled back at the end: a PASS looks like  ERROR: P0001: ALL OK.
do $$
declare
  h uuid := gen_random_uuid(); hb uuid := gen_random_uuid(); n int; s text; c jsonb;
  em text := 'm-' || gen_random_uuid() || '@test.invalid'; es text := 's-' || gen_random_uuid() || '@test.invalid';
  eb text := 'b-' || gen_random_uuid() || '@test.invalid';
  p text := '/' || 'photo';
begin
  insert into hotels (id, slug, name) values (h, 'photo-test', 'Photo Test'), (hb, 'photo-test-b', 'Other');
  insert into staff_users (hotel_id, email, name, role) values (h, em, 'M', 'manager'), (h, es, 'S', 'staff'), (hb, eb, 'B', 'manager');
  insert into room_types (hotel_id, name, total_rooms, nightly_rate) values (h, 'Standard', 3, 40000), (h, 'Suite', 1, 100000);
  insert into web_channels (hotel_id, room_map) values (h, '{"1": {"type": "standard", "name": "Garden Deluxe"}}');
  insert into hotel_photos (hotel_id, subject, path, created_at)
    select h, x.subject, h::text || '/' || x.subject_key || i || '.jpg', now() - interval '1 hour' + make_interval(secs => i)
      from (values ('Standard', 'std', 6), ('Suite', 'suite', 1), ('Pool', 'pool', 5), ('Gym', 'gym', 2)) x(subject, subject_key, many),
           generate_series(1, x.many) i;
  insert into hotel_photos (hotel_id, subject, path) values (hb, 'Pool', hb::text || '/other1.jpg');

  assert (select count(*) from pick_photos(h, array['pool'])) = 4, 'one subject: up to four, any letter case';
  assert (select path from pick_photos(h, array['Pool']) limit 1) = h::text || '/pool1.jpg', 'oldest first';
  assert (select count(*) from pick_photos(h, array['Pool', 'Standard'])) = 6, 'two subjects: three each';
  assert (select count(*) from pick_photos(h, array['Pool', 'Standard', 'Gym'])) = 6, 'three subjects: two each';
  assert (select array_agg(subject) from pick_photos(h, array['Gym', 'Pool'])) = array['Gym', 'Gym', 'Pool', 'Pool', 'Pool'], 'in the order asked';
  assert (select count(*) from pick_photos(h, array['Garden Deluxe'])) = 4 and (select bool_and(subject = 'Standard') from pick_photos(h, array['Garden Deluxe'])), 'a website room name finds its room type';
  assert (select count(*) from pick_photos(h, array['Helipad'])) = 0 and (select count(*) from pick_photos(h, array[]::text[])) = 0, 'nothing for what we do not have';
  assert (select count(*) from pick_photos(hb, array['Pool'])) = 1, 'another hotel sees only its own';
  insert into hotel_photos (hotel_id, subject, path) select hb, 'Room' || i, hb::text || '/many' || i || '.jpg' from generate_series(1, 12) i;
  assert (select count(distinct subject) from pick_photos(hb, array(select 'Room' || i from generate_series(1, 8) i))) = 8, 'eight rooms: one of each, none left out';
  assert (select count(*) from pick_photos(hb, array(select 'Room' || i from generate_series(1, 12) i))) = 10, 'never more than an album holds';
  delete from hotel_photos where hotel_id = hb and subject like 'Room%';

  c := bot_context(h, 1);
  assert c->'photos' = '["Garden Deluxe", "Gym", "Pool", "Standard", "Suite"]'::jsonb, 'the bot is told the subjects and the website room names: ' || (c->'photos')::text;
  assert c ?& array['hotel', 'guest', 'draft', 'knowledge', 'settings', 'rooms', 'history', 'open_items', 'services'], 'and still everything it had before';
  assert bot_context(hb, 1)->'photos' = '["Pool"]'::jsonb, 'per hotel';

  update room_types set name = 'Standard Deluxe' where hotel_id = h and name = 'Standard';
  assert (select count(*) from hotel_photos where hotel_id = h and subject = 'Standard Deluxe') = 6, 'renaming a room keeps its pictures';

  begin insert into hotel_photos (hotel_id, subject, path) values (h, 'Pool', hb::text || '/steal.jpg'); assert false, 'another hotel''s file was listed';
  exception when check_violation then null; end;
  begin insert into hotel_photos (hotel_id, subject, path) values (h, 'Pool', h::text || '/../x.jpg'); assert false, 'a strange path was accepted';
  exception when check_violation then null; end;

  set local role authenticated;
  perform set_config('request.jwt.claims', json_build_object('email', es, 'role', 'authenticated')::text, true);
  assert (select count(*) from hotel_photos where hotel_id = h) = 14, 'staff can see their hotel''s pictures';
  assert (select count(*) from hotel_photos where hotel_id = hb) = 0, 'but not another hotel''s';
  begin insert into hotel_photos (hotel_id, subject, path) values (h, 'Pool', h::text || '/s.jpg'); assert false, 'front desk staff added a picture';
  exception when insufficient_privilege then null; end;
  delete from hotel_photos where hotel_id = h; get diagnostics n = row_count;
  assert n = 0, 'front desk staff cannot remove pictures';
  assert not manages_photo_folder(h::text || '/a.jpg'), 'nor write files';

  perform set_config('request.jwt.claims', json_build_object('email', em, 'role', 'authenticated')::text, true);
  insert into hotel_photos (hotel_id, subject, path) values (h, 'Bar', h::text || '/bar1.jpg');
  delete from hotel_photos where hotel_id = h and subject = 'Bar'; get diagnostics n = row_count;
  assert n = 1, 'a manager adds and removes';
  assert manages_photo_folder(h::text || '/a.jpg') and not manages_photo_folder(hb::text || '/a.jpg') and not manages_photo_folder('junk/a.jpg'), 'files: own folder only';
  insert into storage.objects (bucket_id, name) values ('hotel-photos', h::text || '/up.jpg');
  begin insert into storage.objects (bucket_id, name) values ('hotel-photos', hb::text || '/up.jpg'); assert false, 'a manager wrote into another hotel''s folder';
  exception when insufficient_privilege then null; end;
  begin perform pick_photos(h, array['Pool']); assert false, 'a login called pick_photos directly';
  exception when insufficient_privilege then null; end;

  reset role; set local role anon;
  begin select count(*) into n from hotel_photos; assert false, 'a visitor read the table';
  exception when insufficient_privilege then null; end;
  reset role;

  raise exception 'ALL OK';
end $$;
