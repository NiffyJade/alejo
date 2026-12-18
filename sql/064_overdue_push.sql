-- Phone notification when a guest is past checkout time and still checked in (run after 063; safe to re-run).
--
-- The staff Telegram group already hears this (n8n Scheduler part J, sql/028). This adds the push notification (sql/062): it goes to the
-- devices that chose "Bookings", once per stay per checkout day, from 30 minutes after the hotel's checkout time (setting CHECKOUT_TIME,
-- noon when it cannot be read). The same rule colours the stay red on the dashboard (website/app/stay-core.js). Nobody is checked out by
-- this. A stay that is extended is announced again if it is overdue on its new checkout day.

create table if not exists push_overdue_sent (         -- what was already announced, apart from `bookings` so the booking is not touched
  booking_id uuid not null references bookings(id) on delete cascade,
  check_out  date not null,
  at         timestamptz not null default now(),
  primary key (booking_id, check_out)
);
alter table push_overdue_sent enable row level security;
revoke all on push_overdue_sent from anon, authenticated;
grant all on push_overdue_sent to service_role;

-- "12:00 noon", "11am", "2:30 PM" to minutes after midnight: the same reading as deadlineMinutes() in stay-core.js
create or replace function checkout_minutes(p text) returns int language plpgsql immutable as $$
declare m text[] := regexp_match(lower(coalesce(p, '')), '(\d{1,2})(?:[:.](\d{2}))?\s*(a\.?m\.?|p\.?m\.?|noon|midday)?');
        h int; mi int; w text;
begin
  if m is null then return 720; end if;
  h := m[1]::int; mi := coalesce(m[2], '0')::int; w := replace(coalesce(m[3], ''), '.', '');
  if w = 'pm' and h < 12 then h := h + 12; end if;
  if w = 'am' and h = 12 then h := 0; end if;
  if h > 23 or mi > 59 then return 720; end if;
  return h * 60 + mi;
end $$;

-- p_now is only ever passed by the test
create or replace function push_overdue(p_now timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare h record; v_local timestamp; v_deadline int;
begin
  for h in select id from hotels where active and push_wanted(id) loop
    begin
      v_local := p_now at time zone hotel_tz(h.id);
      v_deadline := checkout_minutes((select value from hotel_settings where hotel_id = h.id and key = 'CHECKOUT_TIME'));
      if extract(hour from v_local) * 60 + extract(minute from v_local) >= v_deadline + 30 then
        -- only today's checkouts: an older stay still checked in is closed by the nightly job, not something to wake a phone for
        with due as (
          insert into push_overdue_sent (booking_id, check_out)
          select id, check_out from bookings where hotel_id = h.id and status = 'checked_in' and check_out = v_local::date
          on conflict do nothing
          returning booking_id
        )
        insert into push_events (hotel_id, kind, sub, booking_id, url)
        select h.id, 'booking', 'overdue', booking_id, '/app/bookings.html' from due;
      end if;
    exception when others then
      raise warning 'push_overdue %: %', h.id, sqlerrm;     -- one hotel's bad data does not silence the others
    end;
  end loop;
end $$;

-- the Telegram alert stamps the booking itself; a new checkout day has not been announced yet
create or replace function reset_overdue_alert() returns trigger language plpgsql as $$
begin
  new.checkout_overdue_alert_sent_at := null;
  return new;
end $$;
drop trigger if exists bookings_reset_overdue on bookings;
create trigger bookings_reset_overdue before update of check_out on bookings
  for each row when (new.check_out is distinct from old.check_out) execute function reset_overdue_alert();

revoke execute on function checkout_minutes(text), push_overdue(timestamptz), reset_overdue_alert() from public, anon, authenticated;
grant execute on function checkout_minutes(text), push_overdue(timestamptz), reset_overdue_alert() to service_role;

select cron.schedule('push-overdue', '*/5 * * * *', 'select public.push_overdue()');
