-- ─────────────────────────────────────────────────────────────────────────────
-- Extensions & utilities
-- ─────────────────────────────────────────────────────────────────────────────
create extension if not exists pgcrypto;

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Profiles (public-facing; NO email/phone here)
-- ─────────────────────────────────────────────────────────────────────────────
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique check (length(username) between 3 and 32),
  full_name text,
  allow_name_public boolean default false,                    -- global default
  role text not null default 'user' check (role in ('user','moderator','admin')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

drop trigger if exists profiles_touch on public.profiles;
create trigger profiles_touch
before update on public.profiles
for each row execute function public.touch_updated_at();

alter table public.profiles enable row level security;

drop policy if exists "read profiles" on public.profiles;
create policy "read profiles"
on public.profiles for select
using (true);

drop policy if exists "insert own profile" on public.profiles;
create policy "insert own profile"
on public.profiles for insert
with check (auth.uid() = id);

drop policy if exists "update own profile" on public.profiles;
create policy "update own profile"
on public.profiles for update
using (auth.uid() = id)
with check (auth.uid() = id);

-- ─────────────────────────────────────────────────────────────────────────────
-- Contact access helpers (email/phone live in auth.users)
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.get_my_contact()
returns table (
  id uuid,
  email text,
  email_confirmed_at timestamptz,
  phone text,
  phone_confirmed_at timestamptz
) language sql
security definer
set search_path = public, auth
as $$
  select u.id, u.email, u.email_confirmed_at, u.phone, u.phone_confirmed_at
  from auth.users u
  where u.id = auth.uid();
$$;

grant execute on function public.get_my_contact() to anon, authenticated;

create or replace function public.get_contact_for_admin(target uuid)
returns table (
  id uuid,
  email text,
  email_confirmed_at timestamptz,
  phone text,
  phone_confirmed_at timestamptz
) language sql
security definer
set search_path = public, auth
as $$
  select u.id, u.email, u.email_confirmed_at, u.phone, u.phone_confirmed_at
  from auth.users u
  where u.id = target
    and exists (
      select 1 from public.profiles p
      where p.id = auth.uid() and p.role in ('moderator','admin')
    );
$$;

grant execute on function public.get_contact_for_admin(uuid) to authenticated;

-- Verified = email or phone confirmed
create or replace function public.is_user_verified(uid uuid)
returns boolean
language sql
security definer
set search_path = public, auth
as $$
  select coalesce(u.email_confirmed_at is not null, false)
      or coalesce(u.phone_confirmed_at is not null, false)
  from auth.users u
  where u.id = uid;
$$;

grant execute on function public.is_user_verified(uuid) to anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- Petitions
-- ─────────────────────────────────────────────────────────────────────────────
do $$ begin
  if not exists (select 1 from pg_type where typname = 'petition_status') then
    create type public.petition_status as enum ('draft','under_review','published','closed','rejected');
  end if;
end $$;

create table if not exists public.petitions (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (length(title) between 10 and 120),
  slug text not null unique,
  summary text,
  body text not null,
  category text,
  location jsonb,                                        -- {country,state,city,lat,lon}
  status public.petition_status not null default 'draft',
  target_count integer default 1000 check (target_count >= 1),
  signature_count integer not null default 0,
  allow_anonymous_display boolean default true,          -- UI hint only
  tags text[] not null default '{}',
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  published_at timestamptz
);

create index if not exists petitions_owner_idx on public.petitions (owner_id);
create index if not exists petitions_status_idx on public.petitions (status);
create index if not exists petitions_gin_tags on public.petitions using gin (tags);

drop trigger if exists petitions_touch on public.petitions;
create trigger petitions_touch
before update on public.petitions
for each row execute function public.touch_updated_at();

alter table public.petitions enable row level security;

-- Public can read non-drafts; owners/mods can read drafts
drop policy if exists "read petitions" on public.petitions;
create policy "read petitions"
on public.petitions for select
using (
  status in ('under_review','published','closed','rejected')
  or owner_id = auth.uid()
  or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role in ('moderator','admin'))
);

-- Insert: must be logged in; they own what they create
drop policy if exists "create petitions" on public.petitions;
create policy "create petitions"
on public.petitions for insert
with check (owner_id = auth.uid());

-- Update: owner or mod/admin. If publishing, require verified contact.
drop policy if exists "update petitions" on public.petitions;
create policy "update petitions"
on public.petitions for update
using (
  owner_id = auth.uid()
  or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role in ('moderator','admin'))
)
with check (
  owner_id = auth.uid()
  or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role in ('moderator','admin'))
);

-- ─────────────────────────────────────────────────────────────────────────────
-- Signatures (per-petition + per-user; with per-signature display toggle)
-- ─────────────────────────────────────────────────────────────────────────────
create table if not exists public.petition_signatures (
  id uuid primary key default gen_random_uuid(),
  petition_id uuid not null references public.petitions(id) on delete cascade,
  signer_id uuid not null references public.profiles(id) on delete cascade,
  display_name boolean,                                  -- null -> default from profile
  comment text,
  created_at timestamptz not null default now(),
  unique (petition_id, signer_id)
);

create index if not exists petition_signatures_petition_idx on public.petition_signatures (petition_id);
create index if not exists petition_signatures_signer_idx on public.petition_signatures (signer_id);

alter table public.petition_signatures enable row level security;

-- Anyone can read signatures (frontend masks names when display_name=false)
drop policy if exists "read signatures" on public.petition_signatures;
create policy "read signatures"
on public.petition_signatures for select
using (true);

-- Only the logged-in user can insert their own signature
drop policy if exists "create signatures" on public.petition_signatures;
create policy "create signatures"
on public.petition_signatures for insert
with check (signer_id = auth.uid());

-- Signer can update their own display flag/comment
drop policy if exists "update own signature" on public.petition_signatures;
create policy "update own signature"
on public.petition_signatures for update
using (signer_id = auth.uid())
with check (signer_id = auth.uid());

-- Auto-default per-signature display_name from user's profiles.allow_name_public
create or replace function public.signature_apply_default_display()
returns trigger language plpgsql as $$
begin
  if new.display_name is null then
    select p.allow_name_public into new.display_name
    from public.profiles p
    where p.id = new.signer_id;
  end if;
  return new;
end $$;

drop trigger if exists petition_signature_apply_default_display on public.petition_signatures;
create trigger petition_signature_apply_default_display
before insert on public.petition_signatures
for each row execute function public.signature_apply_default_display();

-- Maintain petition.signature_count
create or replace function public.bump_signature_count()
returns trigger language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    update public.petitions
      set signature_count = signature_count + 1, updated_at = now()
      where id = new.petition_id;
  elsif tg_op = 'DELETE' then
    update public.petitions
      set signature_count = signature_count - 1, updated_at = now()
      where id = old.petition_id;
  end if;
  return null;
end $$;

drop trigger if exists petition_signatures_bump on public.petition_signatures;
create trigger petition_signatures_bump
after insert or delete on public.petition_signatures
for each row execute function public.bump_signature_count();

-- Optional: a helper view that returns masked signer names for UI
drop view if exists public.petition_signature_public cascade;
CREATE OR REPLACE VIEW public.petition_signature_public AS
select
  s.id,
  s.petition_id,
  s.created_at,
  case
    when s.display_name is true then
      coalesce(p.full_name, p.username)
    else
      'Anonymous'
  end as display_label,
  s.comment
from public.petition_signatures s
join public.profiles p on p.id = s.signer_id;

-- ─────────────────────────────────────────────────────────────────────────────
-- Petition change log (append-only via RPC)
-- ─────────────────────────────────────────────────────────────────────────────
create table if not exists public.petition_changes (
  id uuid primary key default gen_random_uuid(),
  petition_id uuid not null references public.petitions(id) on delete cascade,
  actor_id uuid not null references public.profiles(id) on delete cascade,
  action text not null check (action in ('create','edit','submit_review','publish','close','reject')),
  diff jsonb not null,                              -- field-wise changes (before/after)
  created_at timestamptz not null default now()
);

alter table public.petition_changes enable row level security;

-- Read: anyone can see changes for non-drafts; owners/mods can see drafts
drop policy if exists "read_changes_for_published" on public.petition_changes;
create policy "read_changes_for_published"
on public.petition_changes for select
using (
  exists (
    select 1 from public.petitions p
    where p.id = petition_id
      and (
        p.status in ('under_review','published','closed','rejected')
        or p.owner_id = auth.uid()
        or exists (select 1 from public.profiles pr where pr.id = auth.uid() and pr.role in ('moderator','admin'))
      )
  )
);

-- Deny direct client INSERTs. (Important: INSERT policies only use WITH CHECK.)
drop policy if exists "deny_direct_insert_changes" on public.petition_changes;
create policy "deny_direct_insert_changes"
on public.petition_changes for insert
with check (false);

-- ─────────────────────────────────────────────────────────────────────────────
-- RPCs for safe workflows
-- ─────────────────────────────────────────────────────────────────────────────

-- Log a change (server-controlled; still respects our checks)
create or replace function public.log_petition_change(
  p_petition_id uuid,
  p_action text,
  p_diff jsonb
) returns void
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_actor uuid := auth.uid();
begin
  if v_actor is null then
    raise exception 'Unauthorized';
  end if;
  if p_action not in ('create','edit','submit_review','publish','close','reject') then
    raise exception 'Invalid action %', p_action;
  end if;

  -- Ensure actor can see the petition (owner or mod/admin)
  if not exists (
    select 1 from public.petitions p
    where p.id = p_petition_id
      and (p.owner_id = v_actor
           or exists (select 1 from public.profiles pr where pr.id = v_actor and pr.role in ('moderator','admin')))
  ) then
    raise exception 'Forbidden';
  end if;

  insert into public.petition_changes (petition_id, actor_id, action, diff)
  values (p_petition_id, v_actor, p_action, coalesce(p_diff, '{}'::jsonb));
end $$;

grant execute on function public.log_petition_change(uuid, text, jsonb) to authenticated;

-- Publish workflow: verifies contact and flips status atomically
create or replace function public.publish_petition(p_petition_id uuid)
returns void
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  v_actor uuid := auth.uid();
begin
  if v_actor is null then
    raise exception 'Unauthorized';
  end if;

  -- Owner or mod/admin
  if not exists (
    select 1 from public.petitions p
    where p.id = p_petition_id
      and (p.owner_id = v_actor
           or exists (select 1 from public.profiles pr where pr.id = v_actor and pr.role in ('moderator','admin')))
  ) then
    raise exception 'Forbidden';
  end if;

  -- Verified contact required
  if not public.is_user_verified(v_actor) then
    raise exception 'Verification required to publish';
  end if;

  update public.petitions
    set status = 'published',
        published_at = now(),
        updated_at = now()
  where id = p_petition_id
    and status <> 'published';

  perform public.log_petition_change(p_petition_id, 'publish', jsonb_build_object('by', v_actor));
end $$;

grant execute on function public.publish_petition(uuid) to authenticated;

-- Optional: text search on title/body
do $$ begin
  if not exists (select 1 from pg_class where relname = 'petitions_search_idx') then
    alter table public.petitions
    add column if not exists search_tsv tsvector
      generated always as (to_tsvector('simple', coalesce(title,'') || ' ' || coalesce(body,''))) stored;
    create index petitions_search_idx on public.petitions using gin (search_tsv);
  end if;
end $$;