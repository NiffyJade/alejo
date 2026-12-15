-- Check in or check out several rooms at once (run after 056; safe to re-run).
--
-- A booking of many rooms (a company, a group) is checked in and out as one: the Bookings page shows it as one line and its panel has
-- "Check out all N rooms". Each room still goes through staff_set_status exactly as when done one by one (same rules, the early
-- check-in room check, the early check-out shortening, the activity log, the Telegram message), so nothing here can do what one room
-- could not. One room that cannot be moved (it was already checked out, or no room is free for an early arrival) does not stop the
-- others: the answer lists what was done and what was not, and why.
-- The Telegram message to the staff group joins the rooms of a website booking as well (it already joined a group booking).

create or replace function staff_set_status_many(p_ids uuid[], p_action text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_id      uuid;
  v_r       jsonb;
  v_done    int := 0;
  v_added   int := 0;
  v_removed int := 0;
  v_failed  jsonb := '[]'::jsonb;
begin
  if not is_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_action not in ('checkin', 'checkout') then return jsonb_build_object('ok', false, 'reason', 'action'); end if;
  if p_ids is null or coalesce(array_length(p_ids, 1), 0) = 0 or array_length(p_ids, 1) > 60 then
    return jsonb_build_object('ok', false, 'reason', 'too_many');
  end if;
  for v_id in select distinct x from unnest(p_ids) x loop
    begin
      v_r := staff_set_status(v_id, p_action);
    exception when others then
      v_r := jsonb_build_object('ok', false, 'reason', 'error');
    end;
    if coalesce((v_r ->> 'ok')::boolean, false) then
      v_done := v_done + 1;
      v_added := v_added + coalesce((v_r ->> 'nights_added')::int, 0);
      v_removed := v_removed + coalesce((v_r ->> 'nights_removed')::int, 0);
    else
      v_failed := v_failed || jsonb_build_array(jsonb_build_object('id', v_id, 'reason', v_r ->> 'reason', 'room_type', v_r ->> 'room_type'));
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'done', v_done, 'failed', v_failed, 'nights_added', v_added, 'nights_removed', v_removed);
end $$;
revoke execute on function staff_set_status_many(uuid[], text) from public, anon;
grant execute on function staff_set_status_many(uuid[], text) to authenticated, service_role;

-- the Telegram message joins the rooms of one website booking too (they share a web_ref, not a group id)
create or replace function claim_staff_alerts(p_limit int default 200) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  with pick as (
    select id from staff_alerts
    where sent_at is null and tries < 5 and (claimed_at is null or claimed_at < now() - interval '2 minutes')
    order by id limit greatest(1, least(coalesce(p_limit, 200), 500)) for update skip locked
  ), mark as (
    update staff_alerts a set claimed_at = now(), tries = a.tries + 1 from pick where a.id = pick.id returning a.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', m.id, 'hotel_id', m.hotel_id, 'kind', m.kind, 'booking_id', m.booking_id, 'at', m.created_at,
      'by', (select s.name from staff_users s where s.hotel_id = m.hotel_id and lower(s.email) = m.actor limit 1),
      'tz', hotel_tz(m.hotel_id),
      'booking', case when b.id is null then null else jsonb_build_object(
          'group_id', coalesce(b.group_id::text, b.web_ref), 'guest', g.name, 'phone', g.phone, 'room_type', b.room_type, 'room_number', b.room_number,
          'check_in', b.check_in, 'check_out', b.check_out, 'status', b.status, 'source', b.source, 'by_login', m.actor is not null,
          'total', (b.check_out - b.check_in) * coalesce(b.net_rate, b.nightly_rate, rt.nightly_rate, 0),
          'paid', coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0),
          'method', (select p.method from booking_payments p where p.booking_id = b.id and p.amount > 0 order by p.created_at desc, p.id desc limit 1)) end
    ) order by m.id), '[]'::jsonb) into v
  from mark m
  left join bookings b on b.id = m.booking_id
  left join guests g on g.id = b.guest_id
  left join room_types rt on rt.hotel_id = b.hotel_id and rt.name = b.room_type;
  return v;
end $$;
revoke execute on function claim_staff_alerts(int) from public, anon, authenticated;
grant execute on function claim_staff_alerts(int) to service_role;
