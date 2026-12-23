-- 078: say so when a guest has paid more than the stay costs (paid twice, or too much).
-- Until now a second Flutterwave payment for the same booking was recorded and the staff message still said "Paid in full".
-- Now the payment function reports the excess ('over'), the Telegram message says OVERPAID, and an Inbox item asks staff to refund it.
-- flw_apply and flw_receive are otherwise exactly as in sql/048.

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
                           - (select coalesce(sum(amount), 0) from booking_payments where booking_id = any(v_ids))),
    'over', greatest(0, (select coalesce(sum(amount), 0) from booking_payments where booking_id = any(v_ids))
                        - (select sum((check_out - check_in) * coalesce(net_rate, 0)) from bookings where id = any(v_ids))));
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
  v_over  numeric := 0;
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
  v_over := case when v_state = 'recorded' then coalesce((v_done ->> 'over')::numeric, 0) else 0 end;
  if v_over > 0 then                               -- more has been paid than the stay costs (paid twice, or too much): staff must refund the difference
    insert into escalations (hotel_id, question, kind, category, caller_name, caller_phone)
    values (v_hotel, 'OVERPAID: Flutterwave has taken ' || act_money(v_over) || ' more than the stay costs (website ref ' || v_ref || ', latest payment ' || act_money(v_amt)
                     || '). The guest may have paid twice. Check it in Flutterwave and refund the difference.', 'request', 'booking', v_done ->> 'guest', left(nullif(trim(coalesce(p_phone, '')), ''), 30));
  end if;
  return jsonb_build_object('ok', true, 'hotel_id', v_hotel, 'state', v_state, 'tx_id', v_id, 'over', v_over,
    'alert', case when v_state = 'recorded' then 'Flutterwave confirmed ' || act_money(v_amt) || ' for ' || (v_done ->> 'guest') || '''s website booking (ref ' || v_ref || '). It is recorded, nothing to enter. '
                  || case when v_over > 0 then 'OVERPAID by ' || act_money(v_over) || ': the guest may have paid twice. Refund the difference in Flutterwave.'
                          when (v_done ->> 'balance')::numeric > 0 then 'Still to pay: ' || act_money((v_done ->> 'balance')::numeric) || '.' else 'Paid in full.' end end);
end $$;

do $$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
           and p.proname in ('flw_apply', 'flw_receive') loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;
