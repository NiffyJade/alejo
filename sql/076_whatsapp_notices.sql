-- Messages the hotel starts on WhatsApp, a guest's rating, STOP, and Pidgin for the payment confirmation (run after 075; safe to re-run).
--
-- WhatsApp lets a hotel write to a guest freely only within 24 hours of the guest's last message. Everything the hotel says first (the
-- booking confirmation, the day-before reminder, the checkout reminder, the thank-you with a rating) therefore goes as a TEMPLATE that
-- Meta has approved (execution/whatsapp_templates.json, execution/whatsapp_templates.py). Nothing is sent for a hotel until its number has
-- notices_on = true, which `python execution/whatsapp_templates.py on <slug>` sets only once Meta approved all four.
--
-- Who gets what (the same stay-by-stay rules the Telegram bot follows, so nobody gets both):
--   * only a guest with a usable phone number and NOT linked to the Telegram bot; never a number that wrote STOP (guest_optouts, sql/061);
--   * confirmed  a new booking made by staff or the website (not Telegram, not Booking.com, not one paid for in the WhatsApp chat,
--                not a walk-in already in the house), within 12 hours of the booking, once the number was switched on;
--   * reminder   the day before arrival, from 10:00 hotel time;      checkout   the day of departure, from 08:00;
--   * thanks     two hours or more after checkout (within a day), with the rating buttons;
--   * never between 21:00 and 08:00 hotel time. Rooms booked together are ONE stay and get ONE message.
-- A line is tried three times, then dropped; one that is two days old is dropped. The sender is the edge function `whatsapp-notify`.

alter table whatsapp_numbers add column if not exists notices_on   boolean not null default false;
alter table whatsapp_numbers add column if not exists notices_from timestamptz;
alter table whatsapp_orders  add column if not exists lang text not null default 'en';        -- 'en' | 'pcm' (Nigerian Pidgin): the language the guest booked in

create table if not exists whatsapp_notices (
  id          bigserial primary key,
  hotel_id    uuid not null references hotels(id) on delete cascade,
  kind        text not null check (kind in ('confirmed', 'reminder', 'checkout', 'thanks')),
  group_key   text not null,                         -- the stay: its group, website booking, or booking id
  booking_id  uuid not null,                         -- the first room of the stay (the one a rating is recorded on)
  guest_id    uuid,
  wa_id       text not null,
  number_id   text not null,
  created_at  timestamptz not null default now(),
  claimed_at  timestamptz,
  sent_at     timestamptz,
  tries       int not null default 0,
  status      text not null default 'waiting' check (status in ('waiting', 'sent', 'skipped', 'failed')),
  last_error  text,
  wa_message_id text,
  unique (hotel_id, group_key, kind)
);
create index if not exists whatsapp_notices_waiting on whatsapp_notices (id) where status = 'waiting';
alter table whatsapp_notices enable row level security;
revoke all on whatsapp_notices from anon, authenticated;
grant all on whatsapp_notices to service_role;
grant usage, select on sequence whatsapp_notices_id_seq to service_role;

-- a phone number as WhatsApp writes it: country code first, digits only (null when it cannot be one)
create or replace function wa_id_of(p text) returns text language sql immutable as $$
  select case
    when length(d) < 10 or length(d) > 15 then null
    when d ~ '^0[789][01][0-9]{8}$' then '234' || substr(d, 2)                -- 0803 123 4567
    when d ~ '^[789][01][0-9]{8}$' then '234' || d                            -- 803 123 4567
    when d like '00%' then nullif(substr(d, 3), '')                           -- 00234803...
    when d like '0%' then null                                                -- a landline or something we cannot place
    else d end
  from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') as d) x
$$;

-- ---------------------------------------------------------------- what is due now (run every 5 minutes)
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
       and coalesce(x.source, '') not in ('telegram', 'booking.com') and x.check_out >= x.lnow::date and extract(hour from x.lnow) between 8 and 20
       and (x.web_ref is null or not exists (select 1 from whatsapp_orders o where o.ref = x.web_ref))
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

-- ---------------------------------------------------------------- the sender takes lines and reports back
create or replace function wa_notices_claim(p_limit int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  with c as (
    update whatsapp_notices w set claimed_at = now(), tries = w.tries + 1
     where w.id in (select id from whatsapp_notices where status = 'waiting' and tries < 3 and created_at > now() - interval '2 days'
                       and (claimed_at is null or claimed_at < now() - interval '5 minutes') order by id limit least(greatest(coalesce(p_limit, 20), 1), 50) for update skip locked)
    returning w.*
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', c.id, 'kind', c.kind, 'hotel_id', c.hotel_id, 'wa_id', c.wa_id, 'number_id', c.number_id, 'booking_id', c.booking_id,
      'guest_name', g.name,
      'hotel_name', coalesce((select nullif(btrim(s.value), '') from hotel_settings s where s.hotel_id = c.hotel_id and s.key = 'HOTEL_NAME'), h.name),
      'checkin_time', (select nullif(btrim(s.value), '') from hotel_settings s where s.hotel_id = c.hotel_id and s.key = 'CHECKIN_TIME'),
      'checkout_time', (select nullif(btrim(s.value), '') from hotel_settings s where s.hotel_id = c.hotel_id and s.key = 'CHECKOUT_TIME'),
      'room_map', (select w.room_map from web_channels w where w.hotel_id = c.hotel_id),
      'stay', (select jsonb_build_object('check_in', min(b.check_in), 'check_out', max(b.check_out),
                        'statuses', jsonb_agg(distinct b.status),
                        'rooms', jsonb_agg(jsonb_build_object('room_type', b.room_type, 'room_number', b.room_number, 'ref', upper(left(b.id::text, 8))) order by b.room_type, b.room_number nulls last, b.id))
                 from bookings b where b.hotel_id = c.hotel_id and b.guest_id = c.guest_id and b.status <> 'cancelled'
                   and coalesce(b.group_id::text, b.web_ref, b.id::text) = c.group_key)
    ) order by c.id), '[]'::jsonb) into v
  from c join hotels h on h.id = c.hotel_id left join guests g on g.id = c.guest_id;
  return v;
end $$;

-- p_result: sent | skipped (no longer applies: cancelled, already moved on) | retry (try again later) | failed (do not try again)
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
    where b.hotel_id = w.hotel_id and b.guest_id = w.guest_id and coalesce(b.group_id::text, b.web_ref, b.id::text) = w.group_key and w.kind <> 'confirmed';
  end if;
end $$;

create or replace function wa_notices_tick() returns void
language plpgsql security definer set search_path = public as $$
begin
  perform wa_notices_enqueue();
  if exists (select 1 from whatsapp_notices where status = 'waiting' and tries < 3 and created_at > now() - interval '2 days'
               and (claimed_at is null or claimed_at < now() - interval '5 minutes')) then
    perform net.http_post(url := 'https://uavlejanscnsvjdxfslh.supabase.co/functions/v1/whatsapp-notify',
                          headers := '{"content-type": "application/json"}'::jsonb, body := '{}'::jsonb, timeout_milliseconds := 30000);
  end if;
end $$;

-- ---------------------------------------------------------------- a guest's rating, tapped under the thank-you
create or replace function wa_rate(p_hotel uuid, p_wa_id text, p_booking uuid, p_rating int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_b bookings%rowtype; v_g guests%rowtype; v_prev int; v_esc uuid;
begin
  if p_rating is null or p_rating not between 1 and 5 then return jsonb_build_object('ok', false, 'reason', 'rating'); end if;
  select * into v_b from bookings where id = p_booking and hotel_id = p_hotel for update;       -- another hotel's booking is "not found"
  if not found then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  select * into v_g from guests where id = v_b.guest_id;
  if phone_key(p_wa_id) is null or phone_key(v_g.phone) is distinct from phone_key(p_wa_id) then return jsonb_build_object('ok', false, 'reason', 'not_yours'); end if;
  if v_b.status <> 'checked_out' then return jsonb_build_object('ok', false, 'reason', 'not_finished'); end if;
  if v_b.checked_out_at is not null and v_b.checked_out_at < now() - interval '14 days' then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  v_prev := v_b.rating;
  update bookings set rating = p_rating, rated_at = now() where id = p_booking;
  if p_rating <= 3 and not exists (select 1 from escalations where hotel_id = p_hotel and booking_id = p_booking and question like 'Rated their stay%') then
    insert into escalations (hotel_id, booking_id, guest_id, question, kind, category, caller_name, caller_phone)
    values (p_hotel, p_booking, v_g.id, 'Rated their stay ' || p_rating || ' out of 5', 'complaint', 'other', v_g.name, '+' || regexp_replace(p_wa_id, '\D', '', 'g'))
    returning id into v_esc;
  end if;
  return jsonb_build_object('ok', true, 'rating', p_rating, 'previous', v_prev, 'new_item', v_esc is not null, 'guest_name', v_g.name,
    'room_type', v_b.room_type, 'room_number', v_b.room_number, 'check_in', v_b.check_in, 'check_out', v_b.check_out);
end $$;

-- ---------------------------------------------------------------- STOP: no more messages from the hotel to this number
create or replace function wa_opt_out(p_hotel uuid, p_wa_id text) returns void
language sql security definer set search_path = public as $$
  insert into guest_optouts (hotel_id, phone_key) select p_hotel, phone_key(p_wa_id) where phone_key(p_wa_id) is not null on conflict do nothing
$$;

-- ---------------------------------------------------------------- the payment confirmation in the guest's own language (en | pcm)
create or replace function wa_order_complete(p_hotel uuid, p_ref text, p_amount numeric default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_o    whatsapp_orders%rowtype;
  v_r    jsonb;
  v_ids  jsonb;
  v_esc  uuid;
  v_text text;
  v_what text;
  v_when text;
  v_msg  text;
  v_refs text;
  v_pcm  boolean;
begin
  select * into v_o from whatsapp_orders where ref = left(trim(coalesce(p_ref, '')), 80) and hotel_id = p_hotel for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'unknown'); end if;
  v_pcm := v_o.lang = 'pcm';
  if v_o.status = 'booked' then return jsonb_build_object('ok', true, 'duplicate', true); end if;
  if p_amount is not null and p_amount + 0.01 < v_o.amount then
    update whatsapp_orders set status = 'failed', reason = 'short' where ref = v_o.ref;
    return jsonb_build_object('ok', true, 'booked', false, 'reason', 'short', 'wa_id', v_o.wa_id, 'number_id', v_o.number_id, 'name', v_o.name,
      'message', case when v_pcm then 'We don receive your payment, but e no reach the booking total. The front desk go contact you here soon to sort am out.'
                      else 'We received a payment, but it is less than the booking total. The front desk will contact you here shortly to sort it out.' end);
  end if;
  v_r := website_book(p_hotel, v_o.ref, v_o.name, '+' || v_o.wa_id, v_o.email, v_o.check_in, v_o.check_out, v_o.rooms, 'flutterwave');
  if coalesce((v_r ->> 'booked')::boolean, false) then
    update whatsapp_orders set status = 'booked', reason = null where ref = v_o.ref;
  else
    update whatsapp_orders set status = 'failed', reason = coalesce(v_r ->> 'reason', 'not booked') where ref = v_o.ref;
  end if;
  -- website_book words its staff note for the website; this one came from WhatsApp
  v_esc := (v_r ->> 'escalation_id')::uuid;
  if v_esc is not null then
    update escalations set question = replace(replace(replace(replace(question,
        'Website booking: ', 'WhatsApp booking: '), 'WEBSITE BOOKING NOT ENTERED', 'WHATSAPP BOOKING NOT ENTERED'),
        'The website says it was paid online (Flutterwave).', 'The guest paid on WhatsApp (Flutterwave).'), 'Website ref ', 'Ref ')
     where id = v_esc and hotel_id = p_hotel returning question into v_text;
  end if;
  v_ids := coalesce(v_r -> 'bookings', '[]'::jsonb);
  -- the message the guest gets on WhatsApp: rooms by the names the website (and so the chat) showed
  select string_agg((case when (x ->> 'qty')::int > 1 then (x ->> 'qty') || ' x ' else '' end) || coalesce((select m.value ->> 'name' from web_channels w, jsonb_each(w.room_map) m where w.hotel_id = p_hotel and m.key = x ->> 'id'), 'Room'), ', ')
    into v_what from jsonb_array_elements(v_o.rooms) x;
  v_when := to_char(v_o.check_in, 'Dy FMDD Mon') || ' to ' || to_char(v_o.check_out, 'Dy FMDD Mon') || ' (' || (v_o.check_out - v_o.check_in) || case when v_o.check_out - v_o.check_in = 1 then ' night)' else ' nights)' end;
  select string_agg(x ->> 'ref', ', ') into v_refs from jsonb_array_elements(v_ids) x;
  v_msg := case when coalesce((v_r ->> 'booked')::boolean, false) and v_pcm
    then 'Payment don enter, thank you' || coalesce(' ' || nullif(split_part(trim(v_o.name), ' ', 1), ''), '') || '. Your booking don confirm ✅' || E'\n' || v_what || E'\n' || v_when
         || E'\nPaid: ₦' || to_char(v_o.amount, 'FM999,999,999') || E'\nReference: ' || coalesce(v_refs, '') || E'\n\nWe dey wait to welcome you.'
    when coalesce((v_r ->> 'booked')::boolean, false)
    then 'Payment received, thank you' || coalesce(' ' || nullif(split_part(trim(v_o.name), ' ', 1), ''), '') || '. Your booking is confirmed ✅' || E'\n' || v_what || E'\n' || v_when
         || E'\nPaid: ₦' || to_char(v_o.amount, 'FM999,999,999') || E'\nReference: ' || coalesce(v_refs, '') || E'\n\nWe look forward to welcoming you.'
    when v_pcm then 'We don receive your payment, but the room no dey available again. Abeg forgive us. The front desk go contact you here soon to move you to another room or refund you.'
    else 'We received your payment, but the room is no longer available. I am sorry. The front desk will contact you here shortly to move you to another room or refund you.' end;
  return jsonb_build_object('message', v_msg, 'ok', true, 'booked', coalesce((v_r ->> 'booked')::boolean, false), 'reason', v_r ->> 'reason',
    'wa_id', v_o.wa_id, 'number_id', v_o.number_id, 'name', v_o.name, 'check_in', v_o.check_in, 'check_out', v_o.check_out,
    'amount', v_o.amount, 'refs', (select coalesce(jsonb_agg(x ->> 'ref'), '[]'::jsonb) from jsonb_array_elements(v_ids) x),
    'rooms', (select coalesce(jsonb_agg(x ->> 'room_type'), '[]'::jsonb) from jsonb_array_elements(v_ids) x), 'alert', coalesce(v_text, v_r ->> 'alert'));
end $$;
revoke all on function wa_order_complete(uuid, text, numeric) from public, anon, authenticated;
grant execute on function wa_order_complete(uuid, text, numeric) to service_role;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('wa_notices_enqueue', 'wa_notices_claim', 'wa_notices_finish', 'wa_notices_tick', 'wa_rate', 'wa_opt_out') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;

create extension if not exists pg_cron;
select cron.schedule('whatsapp-notices', '*/5 * * * *', 'select public.wa_notices_tick()');
select cron.schedule('whatsapp-notices-clean', '47 2 * * *', $$delete from public.whatsapp_notices where created_at < now() - interval '60 days'$$);
