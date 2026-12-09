-- 049: what Alejo's own platform admin does inside a hotel is not written to that hotel's activity log (run after 038; safe to re-run).
--   python -I -X utf8 execution/supabase_admin.py sql sql/049_admin_not_logged.sql
--
-- Every trigger and function that records an activity goes through log_activity, so one check here covers them all (bookings, payments,
-- settings, sign-ins ...). The hotel's own owner, managers and front desk are logged exactly as before; automatic work (the bot, the
-- scheduler) too. Entries made earlier are left alone. The staff-team function is covered in its own code (it writes with no login).

create or replace function log_activity(p_hotel uuid, p_action text, p_type text, p_id text, p_summary text, p_details jsonb default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if is_platform_admin() then return; end if;
  insert into activity_log (hotel_id, actor, action, object_type, object_id, summary, details)
  values (p_hotel, nullif(jwt_email(), ''), p_action, p_type, p_id, left(p_summary, 400), p_details);
end $$;

revoke execute on function log_activity(uuid, text, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function log_activity(uuid, text, text, text, text, jsonb) to service_role;
