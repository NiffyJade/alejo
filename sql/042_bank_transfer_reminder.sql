-- Website bank transfers and online payments with no money recorded (run after 040; safe to re-run).
--
-- A website cannot prove a transfer or an online (Flutterwave) payment, so the booking is entered unpaid and staff must check.
-- The Inbox item is re-sent for a while, but it goes quiet as soon as somebody taps Resolve. These two functions follow the money
-- instead: while no payment is recorded on any room of that website booking, the scheduler reminds the staff group, first after
-- 3 hours, then once a day, 3 times in all. Nothing is cancelled. The hotel setting BANK_REMINDER_HOURS changes the first wait;
-- 0 switches it off.

alter table web_bookings add column if not exists reminded_at  timestamptz;
alter table web_bookings add column if not exists remind_count int not null default 0;

create or replace function bank_transfer_due(p_hotel uuid) returns jsonb
language plpgsql as $$
declare
  v_set   text := trim(coalesce((select value from hotel_settings where hotel_id = p_hotel and key = 'BANK_REMINDER_HOURS'), ''));
  v_hours int  := case when v_set ~ '^\d{1,3}$' then v_set::int else 3 end;
  v_due   jsonb;
begin
  if v_hours = 0 then
    return jsonb_build_object('due', '[]'::jsonb);
  end if;

  select coalesce(jsonb_agg(to_jsonb(d) - 'created_at' order by d.created_at), '[]'::jsonb) into v_due
  from (
    select w.reference, w.created_at, w.remind_count + 1 as number,
           floor(extract(epoch from now() - w.created_at) / 3600)::int as hours,
           w.payload ->> 'pay' as pay, w.payload ->> 'name' as name, w.payload ->> 'phone' as phone, w.payload ->> 'proof' as proof,
           s.rooms, s.check_in, s.check_out, s.amount
    from web_bookings w
    cross join lateral (                                  -- the rooms of this website booking that are still on, as they are now
      select string_agg(t.n || ' x ' || t.room_type, ', ' order by t.room_type) as rooms,
             min(t.check_in) as check_in, max(t.check_out) as check_out, round(sum(t.money)) as amount
      from (select b.room_type, count(*) as n, min(b.check_in) as check_in, max(b.check_out) as check_out,
                   sum(coalesce(b.nightly_rate, 0) * (b.check_out - b.check_in) * (1 - b.discount_percent / 100)) as money
            from jsonb_array_elements(w.result -> 'bookings') x
            join bookings b on b.id = (x ->> 'id')::uuid and b.hotel_id = w.hotel_id
            where b.status in ('booked', 'checked_in')
            group by b.room_type) t
    ) s
    where w.hotel_id = p_hotel and w.payload ->> 'pay' in ('bank_transfer', 'flutterwave')
      and s.rooms is not null                             -- not entered, or cancelled: nothing to chase
      and w.remind_count < 3
      and w.created_at <= now() - make_interval(hours => v_hours)
      and (w.reminded_at is null or w.reminded_at <= now() - interval '23 hours')
      -- staff may record the whole transfer on any one of the rooms
      and coalesce((select sum(p.amount) from jsonb_array_elements(w.result -> 'bookings') x
                    join booking_payments p on p.booking_id = (x ->> 'id')::uuid and p.hotel_id = w.hotel_id), 0) <= 0
    order by w.created_at
    limit 6                                               -- one Telegram message; the rest go on the next run
  ) d;

  return jsonb_build_object('due', v_due);
end
$$;

-- after Telegram took the message
create or replace function bank_transfer_mark(p_hotel uuid, p_refs jsonb) returns int
language sql as $$
  with u as (
    update web_bookings set reminded_at = now(), remind_count = remind_count + 1
    where hotel_id = p_hotel and reference in (select jsonb_array_elements_text(coalesce(p_refs, '[]'::jsonb)))
    returning 1)
  select count(*)::int from u
$$;

-- the scheduler only (service role)
revoke all on function bank_transfer_due(uuid) from public, anon, authenticated;
revoke all on function bank_transfer_mark(uuid, jsonb) from public, anon, authenticated;
grant execute on function bank_transfer_due(uuid) to service_role;
grant execute on function bank_transfer_mark(uuid, jsonb) to service_role;
