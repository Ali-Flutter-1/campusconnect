-- ---------------------------------------------------------------------------
-- 0014 — end-to-end encrypted chat (run after 0013).
--
-- The server stores only ciphertext. Keys are made and held on devices:
--
--   chat_devices      one row per installed app: its X25519 public key. The
--                     private key never leaves the phone (Android Keystore-
--                     backed secure storage).
--   chat_room_epochs  the generations of a room's key. A new epoch is created
--                     by a client when a device disappears, so a removed device
--                     cannot read anything sent afterwards.
--   chat_room_keys    the room key of one epoch, wrapped (AES-256-GCM under an
--                     X25519 + HKDF key) for one recipient device by one sender
--                     device. Readable by anyone: useless without the
--                     recipient's private key.
--
-- chat_messages gains ciphertext / nonce / key_epoch / sender_device_id. From
-- now on the server refuses plaintext: an insert or edit must carry ciphertext
-- under the room's latest epoch, from a device of the sender. `content` is
-- forced to ''. Messages sent before this migration keep their plaintext.
--
-- Not encrypted (metadata): who sent what and when, reply links, reactions.
-- ---------------------------------------------------------------------------

-- 1. Devices ------------------------------------------------------------------
create table if not exists public.chat_devices (
  id          uuid primary key,
  user_id     uuid not null default auth.uid()
                references auth.users (id) on delete cascade,
  public_key  text not null,
  created_at  timestamptz not null default now()
);

create index if not exists idx_chat_devices_user on public.chat_devices (user_id);

alter table public.chat_devices enable row level security;

drop policy if exists "devices readable by authenticated" on public.chat_devices;
create policy "devices readable by authenticated" on public.chat_devices
  for select to authenticated using (true);

drop policy if exists "users register their own devices" on public.chat_devices;
create policy "users register their own devices" on public.chat_devices
  for insert to authenticated with check (user_id = auth.uid());
-- No update or delete policy: a device's key is immutable. Devices go away
-- only with their account (cascade), which triggers a key rotation below.

-- 2. Key epochs ---------------------------------------------------------------
create table if not exists public.chat_room_epochs (
  room           text not null,
  epoch          integer not null check (epoch > 0),
  created_by     uuid references public.chat_devices (id) on delete set null,
  needs_rotation boolean not null default false,
  created_at     timestamptz not null default now(),
  primary key (room, epoch)
);

alter table public.chat_room_epochs enable row level security;

drop policy if exists "epochs readable by authenticated" on public.chat_room_epochs;
create policy "epochs readable by authenticated" on public.chat_room_epochs
  for select to authenticated using (true);

drop policy if exists "devices open new epochs" on public.chat_room_epochs;
create policy "devices open new epochs" on public.chat_room_epochs
  for insert to authenticated with check (
    needs_rotation = false
    and created_by in (select id from public.chat_devices where user_id = auth.uid())
  );

-- Epochs are strictly sequential. Two clients racing to open the same epoch
-- collide on the primary key, and the loser re-reads.
create or replace function public.guard_chat_epoch_insert()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.epoch <> coalesce(
       (select max(epoch) from public.chat_room_epochs where room = new.room), 0
     ) + 1 then
    raise exception 'stale chat key epoch';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_chat_epoch_insert on public.chat_room_epochs;
create trigger trg_chat_epoch_insert
  before insert on public.chat_room_epochs
  for each row execute function public.guard_chat_epoch_insert();

-- 3. Wrapped room keys ----------------------------------------------------------
create table if not exists public.chat_room_keys (
  room                text not null,
  epoch               integer not null,
  recipient_device_id uuid not null references public.chat_devices (id) on delete cascade,
  sender_device_id    uuid not null references public.chat_devices (id) on delete cascade,
  wrapped_key         text not null,
  nonce               text not null,
  created_at          timestamptz not null default now(),
  primary key (room, epoch, recipient_device_id),
  foreign key (room, epoch)
    references public.chat_room_epochs (room, epoch) on delete cascade
);

create index if not exists idx_chat_room_keys_recipient
  on public.chat_room_keys (recipient_device_id);

alter table public.chat_room_keys enable row level security;

drop policy if exists "wrapped keys readable by authenticated" on public.chat_room_keys;
create policy "wrapped keys readable by authenticated" on public.chat_room_keys
  for select to authenticated using (true);

drop policy if exists "devices share keys they hold" on public.chat_room_keys;
create policy "devices share keys they hold" on public.chat_room_keys
  for insert to authenticated with check (
    sender_device_id in (select id from public.chat_devices where user_id = auth.uid())
  );

-- 4. Rotation when a device goes away -----------------------------------------
-- The server cannot make a key, so it only flags each room's latest epoch; the
-- next client that holds that key opens a fresh epoch and shares it with the
-- devices that remain.
create or replace function public.flag_chat_key_rotation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.chat_room_epochs e
     set needs_rotation = true
   where e.epoch = (select max(epoch) from public.chat_room_epochs x where x.room = e.room);
  return null;
end;
$$;

drop trigger if exists trg_chat_device_removed on public.chat_devices;
create trigger trg_chat_device_removed
  after delete on public.chat_devices
  for each statement execute function public.flag_chat_key_rotation();

-- 5. Encrypted message columns --------------------------------------------------
alter table public.chat_messages
  add column if not exists ciphertext       text,
  add column if not exists nonce            text,
  add column if not exists key_epoch        integer,
  -- No foreign key on purpose: the id is bound into each message's
  -- authenticated data, so it must outlive the device row.
  add column if not exists sender_device_id uuid;

-- Inserts must be ciphertext under the room's latest epoch, from a device that
-- belongs to the sender (sender_id itself is pinned to auth.uid() by RLS).
create or replace function public.require_encrypted_chat_insert()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.ciphertext is null or new.nonce is null
     or new.key_epoch is null or new.sender_device_id is null then
    raise exception 'chat messages must be end-to-end encrypted';
  end if;
  if new.key_epoch is distinct from
     (select max(epoch) from public.chat_room_epochs where room = new.room) then
    raise exception 'stale chat key epoch';
  end if;
  if not exists (
    select 1 from public.chat_devices
     where id = new.sender_device_id and user_id = new.sender_id
  ) then
    raise exception 'unknown sender device';
  end if;
  new.content := '';
  return new;
end;
$$;

drop trigger if exists trg_chat_require_e2ee on public.chat_messages;
create trigger trg_chat_require_e2ee
  before insert on public.chat_messages
  for each row execute function public.require_encrypted_chat_insert();

-- Replaces 0012's guard: an edit is a new ciphertext (latest epoch, sender's
-- device); a soft delete wipes the ciphertext; nothing else may change.
create or replace function public.guard_chat_message_update()
returns trigger
language plpgsql
set search_path = public
as $$
begin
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

-- 6. Realtime -------------------------------------------------------------------
-- Devices learn about new keys, new devices and rotations as they happen.
do $$
begin
  alter publication supabase_realtime add table public.chat_devices;
exception when duplicate_object then null;
end;
$$;

do $$
begin
  alter publication supabase_realtime add table public.chat_room_epochs;
exception when duplicate_object then null;
end;
$$;

do $$
begin
  alter publication supabase_realtime add table public.chat_room_keys;
exception when duplicate_object then null;
end;
$$;
