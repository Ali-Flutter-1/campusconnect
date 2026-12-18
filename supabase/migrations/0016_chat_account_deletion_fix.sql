-- ---------------------------------------------------------------------------
-- 0016 — fix: deleting an account was blocked or left dangling sender ids
-- (run after 0015).
--
-- Deleting a user makes Postgres set chat_messages.sender_id to null (the
-- foreign key's ON DELETE SET NULL), which is an UPDATE, so the message guard
-- trigger ran on it and:
--   1. raised 'message already deleted' for any message the user had
--      soft-deleted, so the whole account deletion failed;
--   2. otherwise pinned sender_id back to its old value, leaving messages that
--      point at a user who no longer exists.
--
-- The guard now lets that one change through. A client cannot use the same
-- path: RLS requires auth.uid() = sender_id on update, which a null fails.
-- ---------------------------------------------------------------------------

create or replace function public.guard_chat_message_update()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  -- The sender's account was deleted (foreign key ON DELETE SET NULL).
  if new.sender_id is null and old.sender_id is not null then
    return new;
  end if;

  if old.deleted_at is not null then
    raise exception 'message already deleted';
  end if;

  new.id          := old.id;
  new.sender_id   := old.sender_id;
  new.sender_name := old.sender_name;
  new.room        := old.room;
  new.reply_to_id := old.reply_to_id;
  new.created_at  := old.created_at;

  if new.deleted_at is not null then
    new.content          := '';
    new.ciphertext       := null;
    new.nonce            := null;
    new.key_epoch        := null;
    new.sender_device_id := old.sender_device_id;
    new.edited_at        := old.edited_at;
  elsif new.ciphertext is distinct from old.ciphertext then
    if new.ciphertext is null or new.nonce is null or new.key_epoch is null then
      raise exception 'chat messages must be end-to-end encrypted';
    end if;
    if new.key_epoch is distinct from
       (select max(epoch) from public.chat_room_epochs where room = old.room) then
      raise exception 'stale chat key epoch';
    end if;
    if not exists (
      select 1 from public.chat_devices
       where id = new.sender_device_id and user_id = old.sender_id
    ) then
      raise exception 'unknown sender device';
    end if;
    new.content   := '';
    new.edited_at := now();
  else
    -- Includes any attempt to edit by writing plaintext into `content`.
    new.content          := old.content;
    new.nonce            := old.nonce;
    new.key_epoch        := old.key_epoch;
    new.sender_device_id := old.sender_device_id;
    new.edited_at        := old.edited_at;
  end if;

  return new;
end;
$$;

-- Repair messages whose sender was deleted before this fix.
update public.chat_messages m
   set sender_id = null
 where m.sender_id is not null
   and not exists (select 1 from auth.users u where u.id = m.sender_id);
