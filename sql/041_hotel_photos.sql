-- Photos the receptionist can send (run after 040; safe to re-run).
--
-- A manager adds pictures in Settings > Photos and says what each one shows (a room type, the pool, the event hall...).
-- When a guest asks to see something, the website chat and the Telegram bot send those pictures.
-- The files are public (they are for showing to guests); only a hotel's own manager or owner can add or remove them.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('hotel-photos', 'hotel-photos', true, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

create table if not exists hotel_photos (
  id         uuid primary key default gen_random_uuid(),
  hotel_id   uuid not null references hotels(id) on delete cascade,
  subject    text not null check (subject = trim(subject) and length(subject) between 1 and 60),
  path       text not null unique check (path ~ '^[0-9a-f-]{36}/[A-Za-z0-9_-]{1,80}\.(jpg|jpeg|png|webp)$'),
  created_at timestamptz not null default now(),
  check (split_part(path, '/', 1) = hotel_id::text)          -- a hotel can only list files from its own folder
);
create index if not exists hotel_photos_by_subject on hotel_photos (hotel_id, lower(subject), created_at);

alter table hotel_photos enable row level security;
revoke all on hotel_photos from anon;
grant select, insert, update, delete on hotel_photos to authenticated;
grant all on hotel_photos to service_role;
drop policy if exists staff_read     on hotel_photos;
drop policy if exists manager_add    on hotel_photos;
drop policy if exists manager_change on hotel_photos;
drop policy if exists manager_remove on hotel_photos;
create policy staff_read     on hotel_photos for select to authenticated using (is_hotel_staff(hotel_id));
create policy manager_add    on hotel_photos for insert to authenticated with check (has_role(hotel_id, 'manager'));
create policy manager_change on hotel_photos for update to authenticated using (has_role(hotel_id, 'manager')) with check (has_role(hotel_id, 'manager'));
create policy manager_remove on hotel_photos for delete to authenticated using (has_role(hotel_id, 'manager'));

-- the files themselves: the first folder is the hotel's id
create or replace function manages_photo_folder(p_name text) returns boolean language sql stable as $$
  select case when split_part(p_name, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              then has_role(split_part(p_name, '/', 1)::uuid, 'manager') else false end
$$;
drop policy if exists hotel_photos_see    on storage.objects;
drop policy if exists hotel_photos_add    on storage.objects;
drop policy if exists hotel_photos_remove on storage.objects;
create policy hotel_photos_see    on storage.objects for select to authenticated using (bucket_id = 'hotel-photos' and manages_photo_folder(name));
create policy hotel_photos_add    on storage.objects for insert to authenticated with check (bucket_id = 'hotel-photos' and manages_photo_folder(name));
create policy hotel_photos_remove on storage.objects for delete to authenticated using (bucket_id = 'hotel-photos' and manages_photo_folder(name));

-- renaming a room type keeps its pictures
create or replace function photos_follow_room_rename() returns trigger language plpgsql security definer set search_path = public as $$
begin
  update hotel_photos set subject = trim(new.name) where hotel_id = new.hotel_id and lower(subject) = lower(old.name);
  return null;
end
$$;
drop trigger if exists photos_follow_room_rename on room_types;
create trigger photos_follow_room_rename after update of name on room_types
  for each row when (old.name is distinct from new.name) execute function photos_follow_room_rename();

-- Which pictures to send for what a guest asked to see. One subject: up to 4 of it. Several ("show me your rooms"):
-- a few of each, never more than 10 (a Telegram album's limit), so every room gets a place. A room's website name counts as its room type.
create or replace function pick_photos(p_hotel uuid, p_wanted text[]) returns table(subject text, path text)
language sql stable as $$
  with wanted as (
    select lower(trim(u.w)) as w, u.ord from unnest(p_wanted) with ordinality as u(w, ord) where u.ord <= 40),
  names as (
    select w, ord from wanted
    union all
    select lower(m.value ->> 'type'), wanted.ord
      from wanted join web_channels c on c.hotel_id = p_hotel
      cross join lateral jsonb_each(c.room_map) m
     where lower(m.value ->> 'name') = wanted.w),
  hit as (
    select p.subject, p.path, p.created_at, min(n.ord) as ord
      from hotel_photos p join names n on lower(p.subject) = n.w
     where p.hotel_id = p_hotel group by p.id),
  ranked as (
    select h.*, row_number() over (partition by lower(h.subject) order by h.created_at, h.path) as r,
           (select count(distinct lower(subject)) from hit) as subjects
      from hit h)
  select subject, path from ranked
   where r <= case when subjects = 1 then 4 else greatest(1, 6 / subjects) end
   order by ord, lower(subject), r
   limit 10
$$;
revoke all on function pick_photos(uuid, text[]) from public, anon, authenticated;
grant execute on function pick_photos(uuid, text[]) to service_role;

-- the Telegram bot's one context call also says which things it has pictures of (as sql/033, plus 'photos')
create or replace function bot_context(p_hotel uuid, p_chat_id bigint) returns jsonb language sql stable as $$
  with g as (select id, name, phone from guests where hotel_id = p_hotel and telegram_chat_id = p_chat_id)
  select jsonb_build_object(
    'hotel', (select jsonb_build_object('id', h.id, 'slug', h.slug, 'name', h.name, 'timezone', h.timezone) from hotels h where h.id = p_hotel),
    'guest', (select to_jsonb(g) || jsonb_build_object('bookings', coalesce((
                select jsonb_agg(jsonb_build_object('id', b.id, 'room_number', b.room_number, 'room_type', b.room_type,
                                                    'check_in', b.check_in, 'check_out', b.check_out, 'status', b.status))
                from bookings b where b.hotel_id = p_hotel and b.guest_id = g.id), '[]'::jsonb)) from g),
    'draft', (select to_jsonb(d) - 'hotel_id' from booking_drafts d where d.hotel_id = p_hotel and d.chat_id = p_chat_id),
    'knowledge', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'category', category, 'question', question, 'answer', answer))
                           from knowledge_entries where hotel_id = p_hotel), '[]'::jsonb),
    'settings', coalesce((select jsonb_object_agg(key, value) from hotel_settings where hotel_id = p_hotel), '{}'::jsonb),
    'rooms', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'nightly_rate', nightly_rate) order by nightly_rate nulls last)
                       from room_types where hotel_id = p_hotel and active), '[]'::jsonb),
    'history', coalesce((select jsonb_agg(jsonb_build_object('direction', direction, 'text', text) order by created_at desc)
                         from (select direction, text, created_at from messages
                               where hotel_id = p_hotel and (chat_id = p_chat_id or (guest_id is not null and guest_id = (select id from g)))
                               order by created_at desc limit 6) m), '[]'::jsonb),
    'open_items', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'category', category, 'question', left(question, 120),
                                                                'created_at', created_at, 'chase_count', chase_count,
                                                                'last_chased_at', last_chased_at, 'assigned_to', assigned_to) order by created_at)
                            from escalations where hotel_id = p_hotel and guest_chat_id = p_chat_id and status = 'open'), '[]'::jsonb),
    'services', coalesce((select jsonb_agg(jsonb_build_object('name', s.name, 'price', s.price, 'unit', s.unit, 'exclusive', s.exclusive,
                            'booked', case when s.exclusive then coalesce((select jsonb_agg(jsonb_build_array(b.starts_on, b.ends_on) order by b.starts_on)
                                                                           from service_bookings b
                                                                           where b.service_id = s.id and b.hotel_id = p_hotel and b.status = 'booked'
                                                                             and b.ends_on >= (now() at time zone hotel_tz(p_hotel))::date), '[]'::jsonb)
                                           else '[]'::jsonb end) order by s.sort, s.name)
                          from hotel_services s where s.hotel_id = p_hotel and s.active), '[]'::jsonb),
    'photos', coalesce((select jsonb_agg(subject order by subject)             -- with a room's website name, so a guest can use either
                        from (select min(subject) as subject from (
                                select subject from hotel_photos where hotel_id = p_hotel
                                union all
                                select m.value ->> 'name' from web_channels c cross join lateral jsonb_each(c.room_map) m
                                 where c.hotel_id = p_hotel and m.value ->> 'name' is not null
                                   and exists (select 1 from hotel_photos p where p.hotel_id = p_hotel and lower(p.subject) = lower(m.value ->> 'type'))
                              ) a group by lower(subject)) s), '[]'::jsonb)
  )
$$;
