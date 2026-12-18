-- ---------------------------------------------------------------------------
-- 0015 — fix: key rotation fired on deletes that deleted nothing (run after 0014).
--
-- 0014 attached the rotation flag to chat_devices as a FOR EACH STATEMENT
-- trigger. Statement triggers run even when no row is affected, so any user
-- could issue a DELETE that RLS blocks (0 rows) and still force every room to
-- rotate its key. Found by the live end-to-end test.
--
-- A FOR EACH ROW trigger fires only for rows actually deleted, i.e. when an
-- account (and with it its devices) is really removed.
-- ---------------------------------------------------------------------------

drop trigger if exists trg_chat_device_removed on public.chat_devices;
create trigger trg_chat_device_removed
  after delete on public.chat_devices
  for each row execute function public.flag_chat_key_rotation();
