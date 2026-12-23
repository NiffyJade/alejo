-- A WhatsApp guest sees and moves their own stay: "My booking", "Check in", "Check out" (run after 074; safe to re-run).
--
-- On Telegram a guest is linked to their booking by sharing their phone number. On WhatsApp the number the message comes from is
-- already proved by WhatsApp itself, so the guest is found by it: the guests of that hotel whose phone ends in the same ten digits.
--
--   wa_stays(hotel, wa_id, 'list')      the guest's current stays (booked or in house, not over), at most 5
--   wa_stays(hotel, wa_id, 'checkin')   checks in the stay whose arrival day has come (earliest first) and returns the private stay code(s)
--   wa_stays(hotel, wa_id, 'checkout')  checks out the stay in house, once its departure day has come
--
-- Rooms booked together (one group, or one website booking) are one stay and move together; each room keeps its own stay code.
-- What it will not do, and says so: check in before the arrival day (reason 'too_early'), or check out before the departure day
-- (reason 'early'). Leaving early changes what the guest pays (sql/035), so that goes to the front desk, not to a chat.
-- reason: none (no stay found) | too_early | already_in | not_checked_in | early | null (done). `picked` is the stay that was acted on.
-- Only the webhook function (service role) can call it. The status change fires the same staff alert, push and activity log as any other.

create or replace function wa_stays(p_hotel uuid, p_wa_id text, p_action text default 'list') returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_digits text := right(regexp_replace(coalesce(p_wa_id, ''), '\D', '', 'g'), 10);
  v_today  date := (now() at time zone hotel_tz(p_hotel))::date;
  v_stays  jsonb;
  v_pick   jsonb;
  v_ids    uuid[];
  v_reason text;
  v_codes  jsonb;
begin
  if p_action not in ('list', 'checkin', 'checkout') then return jsonb_build_object('ok', false, 'reason', 'action'); end if;
  if length(v_digits) < 10 then return jsonb_build_object('ok', true, 'stays', '[]'::jsonb, 'picked', null, 'reason', 'none'); end if;

  if p_action <> 'list' then       -- two taps at once must not move the same stay twice
    perform b.id from bookings b join guests g on g.id = b.guest_id and g.hotel_id = b.hotel_id
     where b.hotel_id = p_hotel and b.status in ('booked', 'checked_in') and b.check_out >= v_today
       and right(regexp_replace(coalesce(g.phone, ''), '\D', '', 'g'), 10) = v_digits
     for update of b;
  end if;

  select coalesce(jsonb_agg(to_jsonb(x) order by x.check_in, x.check_out, x.gk), '[]'::jsonb) into v_stays from (
    select gk, check_in, check_out,
           case when bool_or(status = 'checked_in') then 'checked_in' else 'booked' end as status,
           (min(guest_name)) as guest_name,
           jsonb_agg(id order by id) as ids,
           jsonb_agg(jsonb_build_object('room_type', room_type, 'room_number', room_number, 'ref', upper(left(id::text, 8)), 'status', status)
                     order by room_type, room_number nulls last, id) as rooms
    from (
      select b.id, b.room_type, b.room_number, b.status, b.check_in, b.check_out, g.name as guest_name,
             coalesce(b.group_id::text, b.web_ref, b.id::text) as gk
      from bookings b join guests g on g.id = b.guest_id and g.hotel_id = b.hotel_id
      where b.hotel_id = p_hotel and b.status in ('booked', 'checked_in') and b.check_out >= v_today
        and right(regexp_replace(coalesce(g.phone, ''), '\D', '', 'g'), 10) = v_digits
    ) m
    group by gk, check_in, check_out
    order by check_in, check_out
    limit 5
  ) x;

  if p_action = 'list' then
    return jsonb_build_object('ok', true, 'stays', v_stays, 'picked', null, 'reason', case when jsonb_array_length(v_stays) = 0 then 'none' end);
  end if;

  if p_action = 'checkin' then
    select s into v_pick from jsonb_array_elements(v_stays) s where s ->> 'status' = 'booked' and (s ->> 'check_in')::date <= v_today limit 1;
    if v_pick is null then
      select s into v_pick from jsonb_array_elements(v_stays) s where s ->> 'status' = 'booked' limit 1;
      if v_pick is not null then v_reason := 'too_early';
      else
        select s into v_pick from jsonb_array_elements(v_stays) s where s ->> 'status' = 'checked_in' limit 1;
        v_reason := case when v_pick is null then 'none' else 'already_in' end;
      end if;
    end if;
  else
    select s into v_pick from jsonb_array_elements(v_stays) s where s ->> 'status' = 'checked_in' limit 1;
    if v_pick is null then
      select s into v_pick from jsonb_array_elements(v_stays) s limit 1;
      v_reason := case when v_pick is null then 'none' else 'not_checked_in' end;
    elsif (v_pick ->> 'check_out')::date > v_today then
      v_reason := 'early';
    end if;
  end if;

  if v_pick is null then return jsonb_build_object('ok', true, 'stays', v_stays, 'picked', null, 'reason', v_reason); end if;
  v_ids := array(select jsonb_array_elements_text(v_pick -> 'ids')::uuid);

  if v_reason is null or v_reason = 'already_in' then
    if p_action = 'checkin' and v_reason is null then
      update bookings set status = 'checked_in', checked_in_at = now() where id = any(v_ids) and status = 'booked';
    elsif p_action = 'checkout' then
      update bookings set status = 'checked_out', checked_out_at = now() where id = any(v_ids) and status = 'checked_in';
    end if;
    if p_action = 'checkin' then      -- the private code(s), only to the guest who has just checked in (or is already in)
      select jsonb_agg(jsonb_build_object('room_number', room_number, 'room_type', room_type, 'code', stay_code) order by room_type, room_number nulls last, id)
        into v_codes from bookings where id = any(v_ids);
      v_pick := v_pick || jsonb_build_object('codes', v_codes);
    end if;
  end if;
  return jsonb_build_object('ok', true, 'stays', v_stays, 'picked', v_pick, 'reason', v_reason);
end $$;
revoke execute on function wa_stays(uuid, text, text) from public, anon, authenticated;
grant execute on function wa_stays(uuid, text, text) to service_role;
