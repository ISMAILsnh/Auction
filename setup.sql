-- Run this ONCE in Supabase: SQL Editor > New query > paste > Run.

-- ========== TABLES ==========
create table rooms (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  host_id uuid not null,
  status text not null default 'waiting'
    check (status in ('waiting','live','paused','ended','closed')),
  timer_enabled boolean not null default true,
  timer_seconds int not null default 60
);
create table participants (
  room_id uuid references rooms(id),
  user_id uuid not null,
  username text not null,
  removed boolean not null default false,
  primary key (room_id, user_id)
);
-- no two people in a room can use the same name
create unique index one_name_per_room on participants (room_id, lower(username));

create table items (
  id bigint generated always as identity primary key,
  room_id uuid not null references rooms(id),
  name text not null,
  description text not null default '',
  image_url text,
  start_price bigint not null check (start_price > 0),
  min_increment bigint not null check (min_increment > 0),
  status text not null default 'pending'
    check (status in ('pending','active','sold','unsold','removed')),
  current_bid bigint,
  current_bidder uuid,
  current_bidder_name text,
  ends_at timestamptz,      -- when the timer finishes
  remaining_seconds int     -- time left while paused
);
-- only one item can be on sale in a room
create unique index one_active_item on items (room_id) where status = 'active';

create table bids (
  id bigint generated always as identity primary key,
  room_id uuid not null references rooms(id),
  item_id bigint not null references items(id),
  user_id uuid not null,
  username text not null,
  amount bigint not null,
  created_at timestamptz not null default now()
);
create table messages (
  id bigint generated always as identity primary key,
  room_id uuid not null references rooms(id),
  username text not null,
  body text not null,
  is_system boolean not null default false,
  created_at timestamptz not null default now()
);
create table transactions (
  item_id bigint primary key references items(id),
  room_id uuid not null references rooms(id),
  buyer_id uuid not null,
  buyer_name text not null,
  seller_id uuid not null,
  seller_name text not null,
  price bigint not null,
  buyer_state text not null default 'pending',
  seller_state text not null default 'pending',
  note text
);

-- ========== HELPERS ==========
create function is_member(p_room uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from participants
    where room_id = p_room and user_id = auth.uid() and not removed);
$$;

create function is_host(p_room uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from rooms where id = p_room and host_id = auth.uid());
$$;

create function sys(p_room uuid, p_body text) returns void
language sql security definer set search_path = public as $$
  insert into messages (room_id, username, body, is_system)
  values (p_room, 'System', p_body, true);
$$;

-- Locks the room, so two actions in one room never run at the same moment.
create function lock_room(p_room uuid) returns rooms
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  select * into r from rooms where id = p_room for update;
  if r.id is null or not is_member(p_room) then raise exception 'You are not in this room'; end if;
  if r.status = 'closed' then raise exception 'This room is closed'; end if;
  return r;
end $$;

create function lock_host(p_room uuid) returns rooms
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  r := lock_room(p_room);
  if r.host_id <> auth.uid() then raise exception 'Only the Host can do this'; end if;
  return r;
end $$;

create function close_item(p_item bigint, p_sold boolean) returns void
language plpgsql security definer set search_path = public as $$
declare i items; h participants;
begin
  select * into i from items where id = p_item;
  if i.status <> 'active' then return; end if;
  if p_sold and i.current_bidder is not null then
    update items set status = 'sold', ends_at = null, remaining_seconds = null where id = p_item;
    select p.* into h from participants p join rooms r on r.id = p.room_id
      where r.id = i.room_id and p.user_id = r.host_id;
    insert into transactions (item_id, room_id, buyer_id, buyer_name, seller_id, seller_name, price)
    values (i.id, i.room_id, i.current_bidder, i.current_bidder_name, h.user_id, h.username, i.current_bid);
    perform sys(i.room_id, i.current_bidder_name || ' won ' || i.name || ' for ' || i.current_bid);
  else
    update items set status = 'unsold', ends_at = null, remaining_seconds = null where id = p_item;
    perform sys(i.room_id, i.name || ' was not sold');
  end if;
end $$;

-- ========== ACTIONS (the website calls these) ==========
create function create_room(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_name text := trim(p_name);
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if char_length(v_name) not between 1 and 20 or lower(v_name) = 'system' then
    raise exception 'Choose a name of 1 to 20 characters'; end if;
  insert into rooms (code, host_id)
  values (upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)), auth.uid())
  returning id into v_id;
  insert into participants (room_id, user_id, username) values (v_id, auth.uid(), v_name);
  perform sys(v_id, v_name || ' created the room');
  return v_id;
end $$;

create function join_room(p_code text, p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare r rooms; p participants; v_name text := trim(p_name);
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  select * into r from rooms where code = upper(trim(p_code)) for update;
  if r.id is null or r.status = 'closed' then raise exception 'Room not found'; end if;
  select * into p from participants where room_id = r.id and user_id = auth.uid();
  if p.removed then raise exception 'The Host removed you from this room'; end if;
  if p.user_id is null then
    if char_length(v_name) not between 1 and 20 or lower(v_name) = 'system' then
      raise exception 'Choose a name of 1 to 20 characters'; end if;
    if exists (select 1 from participants where room_id = r.id and lower(username) = lower(v_name)) then
      raise exception 'That name is taken in this room'; end if;
    insert into participants (room_id, user_id, username) values (r.id, auth.uid(), v_name);
  else
    v_name := p.username;
  end if;
  perform sys(r.id, v_name || ' joined');
  return r.id;
end $$;

create function leave_room(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  select username into v_name from participants
    where room_id = p_room and user_id = auth.uid() and not removed;
  if v_name is not null then perform sys(p_room, v_name || ' left'); end if;
end $$;

create function remove_participant(p_room uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; v_name text; i items; b bids;
begin
  r := lock_host(p_room);
  if p_user = r.host_id then raise exception 'The Host cannot be removed'; end if;
  update participants set removed = true where room_id = p_room and user_id = p_user
    returning username into v_name;
  if v_name is null then return; end if;
  -- if they were winning, go back to the best remaining bid
  select * into i from items where room_id = p_room and status = 'active';
  if i.current_bidder = p_user then
    select x.* into b from bids x
      join participants p on p.room_id = x.room_id and p.user_id = x.user_id and not p.removed
      where x.item_id = i.id order by x.amount desc limit 1;
    update items set current_bid = b.amount, current_bidder = b.user_id,
      current_bidder_name = b.username where id = i.id;
  end if;
  perform sys(p_room, v_name || ' was removed by the Host');
end $$;

create function save_item(p_room uuid, p_item bigint, p_name text, p_desc text,
  p_image text, p_start bigint, p_inc bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform lock_host(p_room);
  if char_length(trim(p_name)) not between 1 and 60 or char_length(p_desc) > 500 then
    raise exception 'Name (1-60) or description (max 500) is not valid'; end if;
  if p_start not between 1 and 1000000000 or p_inc not between 1 and 1000000000 then
    raise exception 'Prices must be from 1 to 1000000000'; end if;
  if p_image is not null and p_image not like 'https://%' then
    raise exception 'Bad image link'; end if;
  if p_item is null then
    insert into items (room_id, name, description, image_url, start_price, min_increment)
    values (p_room, trim(p_name), p_desc, p_image, p_start, p_inc);
  else
    update items set name = trim(p_name), description = p_desc,
      image_url = coalesce(p_image, image_url), start_price = p_start, min_increment = p_inc
    where id = p_item and room_id = p_room and status = 'pending';
    if not found then raise exception 'Bidding already started for this item'; end if;
  end if;
end $$;

create function remove_item(p_room uuid, p_item bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform lock_host(p_room);
  update items set status = 'removed'
    where id = p_item and room_id = p_room and status in ('pending','unsold')
    and not exists (select 1 from bids where item_id = p_item);
  if not found then raise exception 'This item cannot be removed'; end if;
end $$;

create function update_settings(p_room uuid, p_enabled boolean, p_seconds int) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform lock_host(p_room);
  if p_seconds not between 5 and 3600 then raise exception 'Timer must be 5 to 3600 seconds'; end if;
  update rooms set timer_enabled = p_enabled, timer_seconds = p_seconds where id = p_room;
end $$;

create function start_item(p_room uuid, p_item bigint) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; v_name text;
begin
  r := lock_host(p_room);
  if r.status <> 'live' then raise exception 'Start the auction first'; end if;
  if exists (select 1 from items where room_id = p_room and status = 'active') then
    raise exception 'End the current item first'; end if;
  update items set status = 'active', current_bid = null, current_bidder = null,
    current_bidder_name = null,
    ends_at = case when r.timer_enabled then clock_timestamp() + make_interval(secs => r.timer_seconds) end
    where id = p_item and room_id = p_room and status in ('pending','unsold')
    returning name into v_name;
  if v_name is null then raise exception 'This item cannot be started'; end if;
  perform sys(p_room, 'Bidding started for ' || v_name);
end $$;

create function timer_control(p_room uuid, p_action text) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms;
begin
  r := lock_host(p_room);
  if r.status <> 'live' then raise exception 'The auction is not running'; end if;
  if p_action = 'start' then
    update items set ends_at = clock_timestamp() + make_interval(secs => r.timer_seconds)
      where room_id = p_room and status = 'active';
  elsif p_action = 'stop' then
    update items set ends_at = null where room_id = p_room and status = 'active';
  elsif p_action = 'extend' then
    update items set ends_at = greatest(ends_at, clock_timestamp()) + interval '30 seconds'
      where room_id = p_room and status = 'active' and ends_at is not null;
  end if;
end $$;

create function set_auction(p_room uuid, p_action text) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; v_item bigint;
begin
  r := lock_host(p_room);
  if p_action = 'start' and r.status = 'waiting' then
    update rooms set status = 'live' where id = p_room;
  elsif p_action = 'pause' and r.status = 'live' then
    update items set remaining_seconds = greatest(0, ceil(extract(epoch from ends_at - clock_timestamp())))::int,
      ends_at = null where room_id = p_room and status = 'active';
    update rooms set status = 'paused' where id = p_room;
  elsif p_action = 'resume' and r.status = 'paused' then
    update items set ends_at = clock_timestamp() + make_interval(secs => remaining_seconds),
      remaining_seconds = null where room_id = p_room and status = 'active';
    update rooms set status = 'live' where id = p_room;
  elsif p_action in ('end','close') then
    select id into v_item from items where room_id = p_room and status = 'active';
    if v_item is not null then perform close_item(v_item, false); end if;
    update rooms set status = case when p_action = 'end' then 'ended' else 'closed' end where id = p_room;
  else
    raise exception 'That is not possible right now';
  end if;
  perform sys(p_room, 'Host action: ' || p_action);
end $$;

create function end_bidding(p_room uuid, p_sold boolean) returns void
language plpgsql security definer set search_path = public as $$
declare v_item bigint;
begin
  perform lock_host(p_room);
  select id into v_item from items where room_id = p_room and status = 'active';
  if v_item is null then raise exception 'No item is on sale'; end if;
  perform close_item(v_item, p_sold);
end $$;

-- Any member's browser may ask; the SERVER clock decides.
create function expire_item(p_room uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; i items;
begin
  r := lock_room(p_room);
  select * into i from items where room_id = p_room and status = 'active';
  if r.status = 'live' and i.ends_at <= clock_timestamp() then
    perform close_item(i.id, true);
  end if;
end $$;

create function place_bid(p_room uuid, p_item bigint, p_amount bigint) returns void
language plpgsql security definer set search_path = public as $$
declare r rooms; i items; v_name text; v_min bigint;
begin
  r := lock_room(p_room);
  if r.status <> 'live' then raise exception 'The auction is not running'; end if;
  select * into i from items where id = p_item and room_id = p_room;
  if i.status is distinct from 'active' then raise exception 'Bidding is closed'; end if;
  if i.ends_at <= clock_timestamp() then raise exception 'Time is up'; end if;
  v_min := coalesce(i.current_bid + i.min_increment, i.start_price);
  if p_amount is null or p_amount < v_min then raise exception 'Bid at least %', v_min; end if;
  if p_amount > 1000000000000 then raise exception 'Bid is too large'; end if;
  select username into v_name from participants where room_id = p_room and user_id = auth.uid();
  insert into bids (room_id, item_id, user_id, username, amount)
    values (p_room, p_item, auth.uid(), v_name, p_amount);
  update items set current_bid = p_amount, current_bidder = auth.uid(),
    current_bidder_name = v_name where id = p_item;
  perform sys(p_room, v_name || ' bid ' || p_amount);
end $$;

create function send_message(p_room uuid, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform lock_room(p_room);
  if char_length(trim(p_body)) not between 1 and 300 then
    raise exception 'Message must be 1 to 300 characters'; end if;
  insert into messages (room_id, username, body)
    select p_room, username, trim(p_body) from participants
    where room_id = p_room and user_id = auth.uid();
end $$;

create function respond_deal(p_room uuid, p_item bigint, p_side text, p_state text, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare t transactions;
begin
  perform lock_room(p_room);
  select * into t from transactions where item_id = p_item and room_id = p_room;
  if t.item_id is null or p_side not in ('buyer','seller') or p_state not in ('confirmed','cancelled')
    then raise exception 'Not valid'; end if;
  if (p_side = 'buyer' and t.buyer_id <> auth.uid()) or (p_side = 'seller' and t.seller_id <> auth.uid())
    then raise exception 'This is not your deal'; end if;
  if 'cancelled' in (t.buyer_state, t.seller_state) or (t.buyer_state = 'confirmed' and t.seller_state = 'confirmed')
    then raise exception 'This deal is already finished'; end if;
  update transactions set
    buyer_state = case when p_side = 'buyer' then p_state else buyer_state end,
    seller_state = case when p_side = 'seller' then p_state else seller_state end,
    note = coalesce(left(p_note, 200), note)
    where item_id = p_item;
end $$;

create function server_time() returns timestamptz
language sql as $$ select clock_timestamp() $$;

-- ========== SECURITY ==========
-- Browsers may only READ their own room. All changes go through the functions above.
alter table rooms enable row level security;
alter table participants enable row level security;
alter table items enable row level security;
alter table bids enable row level security;
alter table messages enable row level security;
alter table transactions enable row level security;

create policy r on rooms for select to authenticated using (is_member(id));
create policy r on participants for select to authenticated using (is_member(room_id) or user_id = auth.uid());
create policy r on items for select to authenticated using (is_member(room_id));
create policy r on bids for select to authenticated using (is_member(room_id));
create policy r on messages for select to authenticated using (is_member(room_id));
create policy r on transactions for select to authenticated using (is_member(room_id));

revoke insert, update, delete, truncate on rooms, participants, items, bids, messages, transactions from anon, authenticated;
-- internal helpers must not be callable from a browser
revoke execute on function sys(uuid, text), close_item(bigint, boolean), lock_room(uuid), lock_host(uuid)
  from public, anon, authenticated;

-- Newer Supabase projects need this so signed-in players can read (rules above still apply).
grant usage on schema public to authenticated;
grant select on rooms, participants, items, bids, messages, transactions to authenticated;

-- ========== LIVE UPDATES ==========
alter publication supabase_realtime add table rooms, participants, items, bids, messages, transactions;

-- ========== IMAGE UPLOADS ==========
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('item-images', 'item-images', true, 2097152, array['image/png','image/jpeg','image/webp']);

create policy "host uploads item images" on storage.objects for insert to authenticated
with check (bucket_id = 'item-images' and public.is_host(((storage.foldername(name))[1])::uuid));
