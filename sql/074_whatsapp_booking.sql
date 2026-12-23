-- Booking and paying on WhatsApp (run after 073 and 048; safe to re-run).
--
-- A guest asks for a room on WhatsApp, the agent shows a summary with Confirm / Change buttons, and on Confirm it sets the rooms aside and
-- sends a Flutterwave payment link made with THE HOTEL'S OWN Flutterwave account. When Flutterwave reports the payment (the webhook of
-- sql/048), the booking is created exactly as a website booking is (website_book), the payment is recorded on it, and the guest is told.
--
--   whatsapp_drafts        what the guest has said so far (dates, room, how many): one row per guest, ignored after 3 hours
--   whatsapp_orders        one row per payment link sent. `ref` is the Flutterwave tx_ref, "<hotel slug>-wa-<random>": the slug prefix is
--                          what lets sql/048's flw_receive accept it. The booking itself is only written when the money has arrived.
--   hotel_secrets.flutterwave_secret_key   the hotel's Flutterwave secret key, used only by the edge functions to create payment links.
--                          Nothing in the dashboard can read it.
--   wa_order_complete      called by the Flutterwave webhook when a successful charge carries one of our refs: books the rooms.

create table if not exists whatsapp_drafts (
  hotel_id   uuid not null references hotels(id) on delete cascade,
  wa_id      text not null,
  check_in   date,
  check_out  date,
  room_id    text,                                  -- the hotel website's room id (web_channels.room_map key)
  qty        int  not null default 1 check (qty between 1 and 10),
  name       text,
  updated_at timestamptz not null default now(),
  primary key (hotel_id, wa_id)
);

create table if not exists whatsapp_orders (
  ref        text primary key,
  hotel_id   uuid not null references hotels(id) on delete cascade,
  wa_id      text not null,
  number_id  text,                                  -- the hotel's WhatsApp number this chat is on
  name       text not null,
  email      text,
  check_in   date not null,
  check_out  date not null,
  rooms      jsonb not null,                        -- [{id, qty}] in the website's room ids, the shape website_book takes
  amount     numeric(12,2) not null,
  link       text,
  status     text not null default 'awaiting' check (status in ('awaiting', 'booked', 'failed', 'expired')),
  reason     text,                                  -- why a paid order could not be booked
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
create index if not exists whatsapp_orders_hotel on whatsapp_orders (hotel_id, created_at desc);

alter table whatsapp_drafts enable row level security;
alter table whatsapp_orders enable row level security;
revoke all on whatsapp_drafts, whatsapp_orders from anon, authenticated;
grant all on whatsapp_drafts, whatsapp_orders to service_role;

alter table hotel_secrets add column if not exists flutterwave_secret_key text;

-- Called with a successful Flutterwave charge for one of our refs. Safe to call twice (the second call changes nothing).
-- A payment that arrives after the 30 minute hold is still booked if the rooms are free; a payment smaller than the order, or into a
-- room that has been taken, is NOT booked here: the Flutterwave webhook's own "paid but not booked" follow-up then tells staff.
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
begin
  select * into v_o from whatsapp_orders where ref = left(trim(coalesce(p_ref, '')), 80) and hotel_id = p_hotel for update;
  if not found then return jsonb_build_object('ok', false, 'reason', 'unknown'); end if;
  if v_o.status = 'booked' then return jsonb_build_object('ok', true, 'duplicate', true); end if;
  if p_amount is not null and p_amount + 0.01 < v_o.amount then
    update whatsapp_orders set status = 'failed', reason = 'short' where ref = v_o.ref;
    return jsonb_build_object('ok', true, 'booked', false, 'reason', 'short', 'wa_id', v_o.wa_id, 'number_id', v_o.number_id, 'name', v_o.name,
      'message', 'We received a payment, but it is less than the booking total. The front desk will contact you here shortly to sort it out.');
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
  v_msg := case when coalesce((v_r ->> 'booked')::boolean, false)
    then 'Payment received, thank you' || coalesce(' ' || nullif(split_part(trim(v_o.name), ' ', 1), ''), '') || '. Your booking is confirmed ✅' || E'\n' || v_what || E'\n' || v_when
         || E'\nPaid: ₦' || to_char(v_o.amount, 'FM999,999,999') || E'\nReference: ' || coalesce(v_refs, '') || E'\n\nWe look forward to welcoming you.'
    else 'We received your payment, but the room is no longer available. I am sorry. The front desk will contact you here shortly to move you to another room or refund you.' end;
  return jsonb_build_object('message', v_msg, 'ok', true, 'booked', coalesce((v_r ->> 'booked')::boolean, false), 'reason', v_r ->> 'reason',
    'wa_id', v_o.wa_id, 'number_id', v_o.number_id, 'name', v_o.name, 'check_in', v_o.check_in, 'check_out', v_o.check_out,
    'amount', v_o.amount, 'refs', (select coalesce(jsonb_agg(x ->> 'ref'), '[]'::jsonb) from jsonb_array_elements(v_ids) x),
    'rooms', (select coalesce(jsonb_agg(x ->> 'room_type'), '[]'::jsonb) from jsonb_array_elements(v_ids) x), 'alert', coalesce(v_text, v_r ->> 'alert'));
end $$;
revoke all on function wa_order_complete(uuid, text, numeric) from public, anon, authenticated;
grant execute on function wa_order_complete(uuid, text, numeric) to service_role;

-- tidy: a link that was not paid in time is marked expired (the held rooms lapse by themselves); old drafts and orders are removed
create extension if not exists pg_cron;
select cron.schedule('whatsapp-orders-tidy', '*/10 * * * *', $$
  update public.whatsapp_orders set status = 'expired' where status = 'awaiting' and expires_at < now();
  delete from public.whatsapp_drafts where updated_at < now() - interval '1 day';
  delete from public.whatsapp_orders where created_at < now() - interval '30 days'$$);
