-- Rooms free on every night of a stretch, for each room type, in one call (run after 068; safe to re-run).
-- Used by the staff assistant ("how many rooms are free on the 24th?"). It counts what rooms_free() counts: stays that are booked or in house,
-- and rooms blocked off. Only Alejo's own server (service role) may call it; the dashboard and the public cannot.
create or replace function rooms_free_by_night(p_hotel uuid, p_from date, p_days int default 60)
returns table (day date, room_type text, free int)
language sql stable security definer set search_path = public as $$
  select d::date, rt.name,
         greatest(0, rt.total_rooms
           - (select count(*) from bookings b
               where b.hotel_id = rt.hotel_id and b.room_type = rt.name and b.status in ('booked', 'checked_in')
                 and b.check_in <= d::date and b.check_out > d::date)
           - coalesce((select sum(rb.rooms) from room_blocks rb
               where rb.hotel_id = rt.hotel_id and rb.room_type = rt.name and rb.start_date <= d::date and rb.end_date > d::date), 0))::int
  from room_types rt
  cross join generate_series(p_from::timestamp, (p_from + (least(greatest(coalesce(p_days, 60), 1), 120) - 1))::timestamp, interval '1 day') d
  where rt.hotel_id = p_hotel and rt.active and rt.total_rooms > 0
  order by d::date, rt.nightly_rate nulls last, rt.name
$$;
revoke all on function rooms_free_by_night(uuid, date, int) from public, anon, authenticated;
grant execute on function rooms_free_by_night(uuid, date, int) to service_role;
