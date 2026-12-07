-- One Confirm tap, one booking (run after 021; safe to re-run).
--
-- The bot read the booking draft in one step and booked in the next, so two taps arriving together both found the draft and both
-- booked (reproduced with execution/test_confirm_race_live.py). telegram_confirm_booking locks the draft row first and holds it
-- until the booking is committed: the second tap waits, then finds the draft gone and is told it was already handled.
-- telegram_book_room still does the booking itself (availability, guest, limits) and deletes the draft in the same transaction.

create or replace function telegram_confirm_booking(p_hotel uuid, p_chat_id bigint, p_name text, p_phone text, p_verified boolean,
                                                    p_room_type text, p_check_in date, p_check_out date)
returns jsonb language plpgsql as $$
declare
  v_draft booking_drafts%rowtype;
begin
  select * into v_draft from booking_drafts where hotel_id = p_hotel and chat_id = p_chat_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'handled');
  end if;
  -- the guest may have changed the request between reading the summary and this call
  if v_draft.check_in is distinct from p_check_in or v_draft.check_out is distinct from p_check_out
     or lower(coalesce(v_draft.room_type, '')) <> lower(coalesce(p_room_type, '')) then
    return jsonb_build_object('ok', false, 'reason', 'changed');
  end if;
  return telegram_book_room(p_hotel, p_chat_id, p_name, p_phone, p_verified, p_room_type, p_check_in, p_check_out);
end
$$;

-- Only the service-role key (n8n) may call it.
revoke execute on function telegram_confirm_booking(uuid, bigint, text, text, boolean, text, date, date) from public, anon, authenticated;
grant  execute on function telegram_confirm_booking(uuid, bigint, text, text, boolean, text, date, date) to service_role;
