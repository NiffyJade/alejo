-- How a website guest said they would pay, kept on the booking so the dashboard can show it (run after 043; safe to re-run).
--
-- Until now it was only in the Inbox message, which is gone from view once somebody taps Resolve. These columns say what the
-- website said, never that money arrived: money is what staff record in booking_payments.

alter table bookings add column if not exists web_pay   text;      -- 'flutterwave' or 'bank_transfer'
alter table bookings add column if not exists web_ref   text;      -- the website's own reference, to search for at the bank or Flutterwave
alter table bookings add column if not exists web_proof text;      -- the receipt a bank-transfer guest uploaded, if any

-- website_book() writes one web_bookings row after entering the rooms: copy its payment details onto those rooms
create or replace function web_payment_to_bookings() returns trigger
language plpgsql as $$
begin
  if jsonb_typeof(new.result -> 'bookings') = 'array' then     -- a booking that could not be entered has no rooms
    update bookings b
       set web_pay = new.payload ->> 'pay', web_ref = new.reference, web_proof = new.payload ->> 'proof'
      from jsonb_array_elements(new.result -> 'bookings') x
     where b.id = (x ->> 'id')::uuid and b.hotel_id = new.hotel_id;
  end if;
  return new;
end
$$;

drop trigger if exists web_payment_to_bookings on web_bookings;
create trigger web_payment_to_bookings after insert on web_bookings for each row execute function web_payment_to_bookings();

-- website bookings that came in before this
update bookings b
   set web_pay = w.payload ->> 'pay', web_ref = w.reference, web_proof = w.payload ->> 'proof'
  from web_bookings w
 cross join lateral jsonb_array_elements(case when jsonb_typeof(w.result -> 'bookings') = 'array' then w.result -> 'bookings' else '[]'::jsonb end) x
 where b.id = (x ->> 'id')::uuid and b.hotel_id = w.hotel_id and b.web_ref is null;
