-- Guests are checked out automatically at check-out time, and anyone who still owes goes to the Inbox (run after 070; safe to re-run).
--
-- A hotel with the setting AUTO_CHECKOUT = 'on' has every guest due to leave (check_out today or earlier, still "checked in") checked out
-- from its CHECKOUT_TIME (noon when it cannot be read). The job runs every 5 minutes; the dates and prices are not changed. If what was
-- paid for those rooms is less than their total, one Inbox item per guest says how much is owed (category 'unpaid'), with a push to staff
-- phones. The item closes itself when the money is recorded, or staff press Resolve.
--
-- To switch it off for a hotel:  update hotel_settings set value = 'off' where key = 'AUTO_CHECKOUT' and hotel_id = ...;

create or replace function auto_checkout(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare h record; o record; v_local timestamp; v_ids uuid[]; v_count int := 0;
begin
  for h in select ht.id from hotels ht where ht.active and exists (
             select 1 from hotel_settings s where s.hotel_id = ht.id and s.key = 'AUTO_CHECKOUT' and lower(btrim(s.value)) in ('on', 'yes', 'true', '1')) loop
    begin
      v_local := p_now at time zone hotel_tz(h.id);
      continue when extract(hour from v_local) * 60 + extract(minute from v_local)
                    < checkout_minutes((select value from hotel_settings where hotel_id = h.id and key = 'CHECKOUT_TIME'));

      with gone as (
        update bookings set status = 'checked_out', checked_out_at = p_now
         where hotel_id = h.id and status = 'checked_in' and check_out <= v_local::date
        returning id)
      select array_agg(id) into v_ids from gone;
      continue when v_ids is null;
      v_count := v_count + array_length(v_ids, 1);

      for o in
        select x.guest_id, (array_agg(x.id order by x.room_type, x.id))[1] as booking_id,
               string_agg(x.room_type || coalesce(' ' || nullif(x.room_number, ''), ''), ', ' order by x.room_type, x.room_number) as rooms,
               sum(x.total - x.paid) as owed, min(g.name) as name, min(g.phone) as phone
          from (select b.id, b.guest_id, b.room_type, b.room_number,
                       round((b.check_out - b.check_in) * coalesce(b.net_rate, 0), 2) as total,
                       coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0) as paid
                  from bookings b where b.id = any(v_ids)) x
          join guests g on g.id = x.guest_id
         group by x.guest_id
        having sum(x.total - x.paid) > 0
      loop
        -- kind 'question' keeps it out of the 30-minute service target and its repeat alerts
        insert into escalations (hotel_id, guest_id, booking_id, kind, category, question)
        values (h.id, o.guest_id, o.booking_id, 'question', 'unpaid',
                'Checked out still owing ₦' || regexp_replace(to_char(o.owed, 'FM999,999,999,990.00'), '\.00$', '')
                  || ': ' || o.name || ', ' || o.rooms || coalesce(', phone ' || nullif(o.phone, ''), '') || '.');
      end loop;
    exception when others then
      raise warning 'auto_checkout %: %', h.id, sqlerrm;     -- one hotel's bad data does not stop the others
    end;
  end loop;
  return v_count;
end $$;

-- the money is in: the item closes itself. It looks at the rooms that were checked out together (the same moment).
create or replace function close_unpaid_item() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    update escalations e set status = 'answered', staff_answer = '', answered_at = now()
     where e.hotel_id = new.hotel_id and e.status = 'open' and e.category = 'unpaid'
       and e.guest_id = (select guest_id from bookings where id = new.booking_id)
       and (select coalesce(sum(round((b.check_out - b.check_in) * coalesce(b.net_rate, 0), 2)
                              - coalesce((select sum(p.amount) from booking_payments p where p.booking_id = b.id), 0)), 0)
              from bookings b
             where b.guest_id = e.guest_id and b.hotel_id = e.hotel_id and b.status = 'checked_out'
               and b.checked_out_at = (select f.checked_out_at from bookings f where f.id = e.booking_id)) <= 0;
  exception when others then
    null;                                                    -- never get in the way of a payment
  end;
  return null;
end $$;
drop trigger if exists booking_payments_close_unpaid on booking_payments;
create trigger booking_payments_close_unpaid after insert on booking_payments for each row execute function close_unpaid_item();

-- the phone notification names it for what it is
create or replace function push_on_escalation() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_kind text := 'request'; v_title text; v_body text; v_url text := '/app/inbox.html';
begin
  begin
    if not push_wanted(new.hotel_id) or new.status <> 'open' then return null; end if;
    if new.question like 'PAID BUT NOT BOOKED:%' then
      v_kind := 'payment'; v_title := 'Paid but not booked'; v_body := push_words(substr(new.question, 22));
    elsif new.category = 'unpaid' then
      v_kind := 'payment'; v_title := 'Checked out owing money'; v_body := push_words(new.question);
    elsif new.question like 'Website chat: %' then
      v_kind := 'chat';
      v_title := case when new.kind = 'emergency' then '🚨 Emergency on the website chat' else 'Website visitor wants a callback' end;
      v_body := push_words(concat_ws(': ', nullif(new.caller_name, ''), substr(new.question, 15)));
    else
      v_title := case new.kind when 'emergency' then '🚨 Emergency' when 'complaint' then 'Guest complaint'
                               when 'request' then 'Guest request' else 'A guest needs an answer' end;
      v_body := push_words(new.question);
    end if;
    insert into push_events (hotel_id, kind, title, body, url, actor)
    values (new.hotel_id, v_kind, v_title, v_body, v_url, nullif(jwt_email(), ''));
  exception when others then
    null;
  end;
  return null;
end $$;

revoke all on function auto_checkout(timestamptz), close_unpaid_item() from public, anon, authenticated;
grant execute on function auto_checkout(timestamptz) to service_role;

-- on for every hotel there is today; a hotel added later starts without it
insert into hotel_settings (hotel_id, key, value) select id, 'AUTO_CHECKOUT', 'on' from hotels where active on conflict (hotel_id, key) do nothing;

select cron.schedule('auto-checkout', '*/5 * * * *', 'select public.auto_checkout()');
