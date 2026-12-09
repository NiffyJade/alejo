-- Show people by name, not email ("Booked by", "discount given by", "cancelled by").
-- Staff can read only their own staff_users row, so the dashboard asks for the names of one hotel's people through staff_names().

-- the name behind a staff email at one hotel; someone since removed is found in the activity log. null when nothing is known.
create or replace function person_name(p_hotel uuid, p_email text) returns text
language sql stable security definer set search_path = public as $$
  select case when nullif(trim(coalesce(p_email, '')), '') is null then null else coalesce(
    (select nullif(trim(s.name), '') from staff_users s where s.hotel_id = p_hotel and lower(s.email) = lower(trim(p_email)) limit 1),
    (select nullif(trim(s.name), '') from staff_users s join platform_admins a on lower(a.email) = lower(s.email) where lower(s.email) = lower(trim(p_email)) limit 1),
    (select nullif(substring(l.summary from '^Removed (.*) from the team$'), '') from activity_log l
      where l.hotel_id = p_hotel and l.action = 'team_changed' and lower(l.object_id) = lower(trim(p_email)) and l.summary like 'Removed %' and l.summary not like '%@%'
      order by l.at desc limit 1),
    (select 'Alejo admin' from platform_admins a where lower(a.email) = lower(trim(p_email)) limit 1)) end
$$;

-- email -> name for everyone who may appear on this hotel's bookings
create or replace function staff_names(p_hotel uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not coalesce(is_hotel_staff(p_hotel), false) then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_object_agg(e.email, person_name(p_hotel, e.email))
      from (select lower(email) as email from staff_users where hotel_id = p_hotel
            union select lower(email) from platform_admins
            union select lower(object_id) from activity_log where hotel_id = p_hotel and action = 'team_changed' and object_id like '%@%') e
     where person_name(p_hotel, e.email) is not null), '{}'::jsonb);
end $$;

-- the "payment undone" lines in the activity log name the person too
do $$
declare f text; def text; patched text;
begin
  foreach f in array array['staff_undo_payment', 'staff_undo_service_payment'] loop
    select pg_get_functiondef(p.oid) into def from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = f;
    patched := replace(def, $old$coalesce(nullif(v_p.recorded_by, ''), 'the system') || ') for '$old$,
                            $new$coalesce(person_name(v_p.hotel_id, v_p.recorded_by), nullif(v_p.recorded_by, ''), 'the system') || ') for '$new$);
    if patched = def and position('person_name(v_p.hotel_id' in def) = 0 then raise exception 'could not update %', f; end if;
    execute patched;
  end loop;
end $$;

revoke execute on function person_name(uuid, text) from public, anon, authenticated;
grant execute on function person_name(uuid, text) to service_role;
revoke execute on function staff_names(uuid) from public, anon;
grant execute on function staff_names(uuid) to authenticated, service_role;
