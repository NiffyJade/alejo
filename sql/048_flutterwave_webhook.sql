-- Flutterwave tells Alejo when a website payment succeeds (webhook, no secret API key needed), and Alejo records the money on the
-- website booking. The webhook is proved by the "secret hash" the hotel types into its Flutterwave dashboard; only its sha256 is
-- stored (execution/set_flutterwave_hash.py). Edge function: supabase/functions/flutterwave-webhook.
--   booking already in Alejo  -> recorded at once
--   booking not there yet     -> kept as 'waiting' and recorded the moment the booking arrives
--   booking never arrives     -> flw_follow_up() puts an item in the Inbox so staff can call the guest

alter table web_channels add column if not exists flw_hash text;
create unique index if not exists web_channels_flw_hash on web_channels (flw_hash) where flw_hash is not null;

create table if not exists flw_payments (            -- one row per Flutterwave transaction: a repeated message changes nothing
  hotel_id    uuid not null references hotels(id) on delete cascade,
  tx_id       text not null,
  tx_ref      text not null,
  amount      numeric(12,2) not null check (amount > 0),
  payer_name  text,
  payer_phone text,
  state       text not null default 'waiting' check (state in ('waiting', 'recorded', 'already', 'unmatched')),
  received_at timestamptz not null default now(),
  primary key (hotel_id, tx_id)
);
create index if not exists flw_payments_ref on flw_payments (hotel_id, tx_ref);
alter table flw_payments enable row level security;
revoke all on flw_payments from anon, authenticated;
grant all on flw_payments to service_role;

-- record whatever is waiting for this website reference, if its rooms are in Alejo
create or replace function flw_apply(p_hotel uuid, p_ref text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_p     flw_payments%rowtype;
  v_ids   uuid[];
  v_hand  numeric;
  v_state text;
  v_done  numeric := 0;
  v_esc   uuid;
begin
  select array_agg(id order by created_at, id) into v_ids from bookings where hotel_id = p_hotel and web_ref = p_ref and status <> 'cancelled';
  if v_ids is null then return jsonb_build_object('recorded', 0); end if;
  perform 1 from bookings where id = any(v_ids) order by id for update;
  for v_p in select * from flw_payments where hotel_id = p_hotel and tx_ref = p_ref and state in ('waiting', 'unmatched') order by received_at for update loop
    -- staff may have checked Flutterwave and typed it in already: do not count it twice
    select coalesce(sum(amount), 0) into v_hand from booking_payments
     where booking_id = any(v_ids) and lower(coalesce(method, '')) = 'flutterwave' and recorded_by is distinct from 'Flutterwave';
    if v_hand >= v_p.amount then
      v_state := 'already';
    else
      perform spread_payment(v_ids, v_p.amount, 'flutterwave', 'transaction ' || v_p.tx_id, 'Flutterwave');
      v_state := 'recorded';
      v_done := v_done + v_p.amount;
    end if;
    update flw_payments set state = v_state where hotel_id = p_hotel and tx_id = v_p.tx_id;
  end loop;
  if v_done > 0 then                               -- the Inbox item said "NOT yet confirmed": say that it now is
    select (result ->> 'escalation_id')::uuid into v_esc from web_bookings where hotel_id = p_hotel and reference = p_ref;
    update escalations set question = question || ' UPDATE: Flutterwave confirmed ' || act_money(v_done) || ' and it is recorded on the booking.'
     where id = v_esc and hotel_id = p_hotel;
  end if;
  return jsonb_build_object('recorded', v_done,
    'guest', (select act_guest(guest_id) from bookings where id = v_ids[1]),
    'balance', greatest(0, (select sum((check_out - check_in) * coalesce(net_rate, 0)) from bookings where id = any(v_ids))
                           - (select coalesce(sum(amount), 0) from booking_payments where booking_id = any(v_ids))));
end $$;

-- one successful charge reported by Flutterwave. p_hash is the sha256 of the verif-hash header.
create or replace function flw_receive(p_hash text, p_tx_id text, p_ref text, p_amount numeric, p_currency text, p_status text,
                                       p_name text default null, p_phone text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_hotel uuid;
  v_slug  text;
  v_ref   text := left(trim(coalesce(p_ref, '')), 80);
  v_id    text := left(trim(coalesce(p_tx_id, '')), 60);
  v_amt   numeric := round(coalesce(p_amount, 0), 2);
  v_done  jsonb;
  v_state text;
begin
  select w.hotel_id, h.slug into v_hotel, v_slug from web_channels w join hotels h on h.id = w.hotel_id
   where w.flw_hash = p_hash and nullif(p_hash, '') is not null and h.active;
  if not found then return jsonb_build_object('ok', false, 'reason', 'hash'); end if;
  -- other money on the hotel's Flutterwave account (payment links, a till) is none of Alejo's business: website references only
  if lower(coalesce(p_status, '')) <> 'successful' or v_id = '' or v_amt <= 0 or v_amt > 100000000 or lower(v_ref) not like lower(v_slug) || '-%' then
    return jsonb_build_object('ok', true, 'ignored', true, 'hotel_id', v_hotel);
  end if;
  if upper(coalesce(p_currency, '')) <> 'NGN' then
    return jsonb_build_object('ok', true, 'ignored', true, 'hotel_id', v_hotel,
      'alert', 'Flutterwave: a website payment was made in ' || left(coalesce(p_currency, 'another currency'), 6) || ' (ref ' || v_ref || '). Alejo records naira only, so check it in Flutterwave.');
  end if;
  perform pg_advisory_xact_lock(hashtext('webref:' || v_hotel::text || ':' || v_ref));   -- the same lock website_book() takes
  insert into flw_payments (hotel_id, tx_id, tx_ref, amount, payer_name, payer_phone)
  values (v_hotel, v_id, v_ref, v_amt, left(nullif(trim(coalesce(p_name, '')), ''), 80), left(nullif(trim(coalesce(p_phone, '')), ''), 30))
  on conflict (hotel_id, tx_id) do nothing;
  if not found then return jsonb_build_object('ok', true, 'duplicate', true, 'hotel_id', v_hotel); end if;
  v_done := flw_apply(v_hotel, v_ref);
  select state into v_state from flw_payments where hotel_id = v_hotel and tx_id = v_id;
  return jsonb_build_object('ok', true, 'hotel_id', v_hotel, 'state', v_state, 'tx_id', v_id,
    'alert', case when v_state = 'recorded' then 'Flutterwave confirmed ' || act_money(v_amt) || ' for ' || (v_done ->> 'guest') || '''s website booking (ref ' || v_ref || '). It is recorded, nothing to enter. '
                  || case when (v_done ->> 'balance')::numeric > 0 then 'Still to pay: ' || act_money((v_done ->> 'balance')::numeric) || '.' else 'Paid in full.' end end);
end $$;

-- a little later: money still without a booking becomes something for staff to do (asked once)
create or replace function flw_follow_up(p_hotel uuid, p_tx_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_p    flw_payments%rowtype;
  v_text text;
begin
  select * into v_p from flw_payments where hotel_id = p_hotel and tx_id = p_tx_id;
  if not found then return jsonb_build_object('ok', true); end if;
  perform pg_advisory_xact_lock(hashtext('webref:' || p_hotel::text || ':' || v_p.tx_ref));
  perform flw_apply(p_hotel, v_p.tx_ref);
  update flw_payments set state = 'unmatched' where hotel_id = p_hotel and tx_id = p_tx_id and state = 'waiting' returning * into v_p;
  if not found then return jsonb_build_object('ok', true); end if;
  v_text := 'PAID BUT NOT BOOKED: Flutterwave received ' || act_money(v_p.amount) || ' from ' || coalesce(v_p.payer_name, 'a guest')
         || coalesce(', ' || v_p.payer_phone, '') || ' (website ref ' || v_p.tx_ref || ') and there is no booking for it in Alejo. Call the guest, then enter the booking and record the payment.';
  insert into escalations (hotel_id, question, kind, category, caller_name, caller_phone)
  values (p_hotel, v_text, 'request', 'booking', v_p.payer_name, v_p.payer_phone);
  return jsonb_build_object('ok', true, 'alert', v_text);
end $$;

-- what Flutterwave has confirmed for a website reference (web-guest adds it to the new-booking message)
create or replace function flw_status(p_hotel uuid, p_ref text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum(amount), 0) from flw_payments where hotel_id = p_hotel and tx_ref = left(trim(coalesce(p_ref, '')), 80) and state = 'recorded'
$$;

-- a booking that arrives after its payment picks it up. Runs after web_payment_to_bookings (triggers fire in name order),
-- and a fault here must never lose a website booking.
create or replace function web_flutterwave_waiting() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    perform flw_apply(new.hotel_id, new.reference);
  exception when others then
    raise warning 'flutterwave payment not applied to %: %', new.reference, sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists web_zz_flutterwave on web_bookings;
create trigger web_zz_flutterwave after insert on web_bookings for each row execute function web_flutterwave_waiting();

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('flw_apply', 'flw_receive', 'flw_follow_up', 'flw_status', 'web_flutterwave_waiting') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;
