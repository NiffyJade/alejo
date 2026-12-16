-- A confirmation to the GUEST on Telegram when a booking is made for a guest who is already linked to the hotel's bot (run after 059).
--
-- A bot can only message someone who has opened it, so this reaches guests the bot already knows: a returning guest, or one whose phone
-- number matched. A brand-new walk-in is not reachable until they open the bot; then the reminder, stay code and thank-you follow as before.
-- It reuses the staff-alert line (sql/055): the booking trigger writes a `guest_booked` line, and the `staff-alerts` edge function sends it
-- from the hotel's own bot to the guest's own chat, one message for all the rooms of one booking.
--
-- Sent when: the booking is new, its source is not Telegram (the bot confirms its own bookings) and not Booking.com (that site confirms
-- its own), it is booked or checked in at once (not one written down after the guest left), and the stay has not ended.
-- To switch it off for a hotel, set the hotel setting GUEST_CONFIRMATION to "off". It is separate from BOOKING_ALERTS (the staff message).

alter table staff_alerts drop constraint if exists staff_alerts_kind_check;
alter table staff_alerts add constraint staff_alerts_kind_check check (kind in ('booked', 'checked_in', 'checked_out', 'auto_closed', 'guest_booked'));

create or replace function alert_on_booking() returns trigger language plpgsql security definer set search_path = public as $$
declare k text; who text := nullif(jwt_email(), '');
begin
  begin
    if tg_op = 'INSERT' and coalesce(new.source, '') not in ('telegram', 'booking.com') and new.status in ('booked', 'checked_in')
       and new.check_out >= (now() at time zone hotel_tz(new.hotel_id))::date
       and exists (select 1 from guests g where g.id = new.guest_id and g.telegram_chat_id is not null)
       and not exists (select 1 from hotel_settings where hotel_id = new.hotel_id and key = 'GUEST_CONFIRMATION' and lower(btrim(value)) in ('off', 'no', 'false', '0')) then
      insert into staff_alerts (hotel_id, kind, booking_id, actor) values (new.hotel_id, 'guest_booked', new.id, who);
    end if;
    if exists (select 1 from hotel_settings where hotel_id = new.hotel_id and key = 'BOOKING_ALERTS' and lower(btrim(value)) in ('off', 'no', 'false', '0')) then
      return null;
    end if;
    if tg_op = 'INSERT' then
      if coalesce(new.source, '') = 'telegram' then return null; end if;      -- the Telegram bot announces its own bookings
      k := 'booked';
    elsif new.status is distinct from old.status then
      if new.status = 'checked_in' and old.status = 'booked' then
        k := 'checked_in';
      elsif new.status = 'checked_out' and old.status = 'checked_in' then
        k := case when who is null and new.check_out < (now() at time zone hotel_tz(new.hotel_id))::date then 'auto_closed' else 'checked_out' end;
      end if;
    end if;
    if k is not null then
      insert into staff_alerts (hotel_id, kind, booking_id, actor) values (new.hotel_id, k, new.id, who);
    end if;
  exception when others then
    null;                                                                       -- never get in the way of a booking
  end;
  return null;
end $$;

-- the same lines as sql/057, plus the hotel's name and the guest's own Telegram chat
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
      'tz', hotel_tz(m.hotel_id), 'hotel_name', (select h.name from hotels h where h.id = m.hotel_id),
      'booking', case when b.id is null then null else jsonb_build_object(
          'group_id', coalesce(b.group_id::text, b.web_ref), 'guest', g.name, 'phone', g.phone, 'room_type', b.room_type, 'room_number', b.room_number,
          'guest_chat', g.telegram_chat_id, 'check_in', b.check_in, 'check_out', b.check_out, 'status', b.status, 'source', b.source, 'by_login', m.actor is not null,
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
