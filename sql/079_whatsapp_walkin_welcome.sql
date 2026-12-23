-- 079: a welcome message for walk-in guests whose phone number the front desk took (kind 'welcome', template walkin_welcome).
--   * Sent once per stay, right away (any hour: the guest is at the desk), to a walk-in booking made or checked in within the last 12 hours,
--     once the number was switched on. The same rules as the other messages apply: a usable number, not on Telegram, never after STOP.
--   * A walk-in arriving today no longer gets "booking confirmed" (that wording is for someone who has not arrived yet): the welcome replaces it.
--     A desk booking for a later day (the desk's default source is also 'walk-in') is still confirmed as before.
-- The other kinds are exactly as in sql/076.

alter table whatsapp_notices drop constraint if exists whatsapp_notices_kind_check;
alter table whatsapp_notices add constraint whatsapp_notices_kind_check check (kind in ('confirmed', 'reminder', 'checkout', 'thanks', 'welcome'));

create or replace function wa_notices_enqueue() returns int
language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  with base as (
    select b.id, b.hotel_id, b.guest_id, b.status, b.check_in, b.check_out, b.source, b.created_at, b.checked_out_at, b.web_ref,
           b.reminder_sent_at, b.checkout_reminder_sent_at, b.thanks_sent_at,
           coalesce(b.group_id::text, b.web_ref, b.id::text) as gk,
           wa_id_of(g.phone) as wa_id, (now() at time zone hotel_tz(b.hotel_id)) as lnow, n.phone_number_id, n.notices_from as nfrom
    from bookings b
    join guests g on g.id = b.guest_id and g.hotel_id = b.hotel_id
    join lateral (select phone_number_id, notices_from from whatsapp_numbers
                   where hotel_id = b.hotel_id and active and notices_on order by phone_number_id limit 1) n on true
    where b.status in ('booked', 'checked_in', 'checked_out') and b.check_out >= current_date - 3
      and g.telegram_chat_id is null and wa_id_of(g.phone) is not null
      and not exists (select 1 from guest_optouts o where o.hotel_id = b.hotel_id and o.phone_key = phone_key(g.phone))
  ), due as (
    select 'confirmed'::text as kind, x.* from base x
     where x.status = 'booked' and x.created_at > now() - interval '12 hours' and x.created_at >= coalesce(x.nfrom, '-infinity')
       and coalesce(x.source, '') not in ('telegram', 'booking.com') and not (x.source = 'walk-in' and x.check_in <= x.lnow::date) and x.check_out >= x.lnow::date and extract(hour from x.lnow) between 8 and 20
       and (x.web_ref is null or not exists (select 1 from whatsapp_orders o where o.ref = x.web_ref))
    union all
    select 'welcome', x.* from base x                                          -- a walk-in whose number the desk took: welcome, at any hour (they are standing there)
     where x.source = 'walk-in' and x.status in ('booked', 'checked_in') and x.check_in <= x.lnow::date and x.check_out >= x.lnow::date
       and x.created_at > now() - interval '12 hours' and x.created_at >= coalesce(x.nfrom, '-infinity')
    union all
    select 'reminder', x.* from base x
     where x.status = 'booked' and x.check_in = x.lnow::date + 1 and x.reminder_sent_at is null and extract(hour from x.lnow) between 10 and 20
       and x.created_at < now() - interval '12 hours'                            -- a booking made in the last 12 hours was just confirmed instead
    union all
    select 'checkout', x.* from base x
     where x.status = 'checked_in' and x.check_out = x.lnow::date and x.checkout_reminder_sent_at is null and extract(hour from x.lnow) between 8 and 20
    union all
    select 'thanks', x.* from base x
     where x.status = 'checked_out' and x.thanks_sent_at is null and x.checked_out_at between now() - interval '1 day' and now() - interval '2 hours'
       and x.checked_out_at >= coalesce(x.nfrom, '-infinity') and extract(hour from x.lnow) between 8 and 20
  )
  insert into whatsapp_notices (hotel_id, kind, group_key, booking_id, guest_id, wa_id, number_id)
  select distinct on (hotel_id, gk, kind) hotel_id, kind, gk, id, guest_id, wa_id, phone_number_id from due order by hotel_id, gk, kind, id
  on conflict (hotel_id, group_key, kind) do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

create or replace function wa_notices_finish(p_id bigint, p_result text, p_note text default null, p_wamid text default null) returns void
language plpgsql security definer set search_path = public as $$
declare w whatsapp_notices%rowtype;
begin
  update whatsapp_notices set
    status = case p_result when 'sent' then 'sent' when 'skipped' then 'skipped' when 'failed' then 'failed' else case when tries >= 3 then 'failed' else 'waiting' end end,
    sent_at = case when p_result = 'sent' then now() end, last_error = left(p_note, 200), wa_message_id = coalesce(p_wamid, wa_message_id),
    claimed_at = case when p_result = 'retry' then null else claimed_at end
  where id = p_id returning * into w;
  if found and p_result = 'sent' then          -- the stay's own marks, so no other way of messaging the guest repeats it
    update bookings b set
      reminder_sent_at          = case when w.kind = 'reminder' then coalesce(b.reminder_sent_at, now()) else b.reminder_sent_at end,
      checkout_reminder_sent_at = case when w.kind = 'checkout' then coalesce(b.checkout_reminder_sent_at, now()) else b.checkout_reminder_sent_at end,
      thanks_sent_at            = case when w.kind = 'thanks' then coalesce(b.thanks_sent_at, now()) else b.thanks_sent_at end,
      rating_prompted_at        = case when w.kind = 'thanks' then coalesce(b.rating_prompted_at, now()) else b.rating_prompted_at end
    where b.hotel_id = w.hotel_id and b.guest_id = w.guest_id and coalesce(b.group_id::text, b.web_ref, b.id::text) = w.group_key and w.kind not in ('confirmed', 'welcome');
  end if;
end $$;
