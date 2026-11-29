-- Denver Spotlight — Migration 0003
-- Organizations, profiles, security-definer helpers, staff invites.
-- Authoritative copy: ~/Desktop/DNVRSPOTLGHTSB/SPOTLGHTSB/supabase/migrations/
-- Depends on: 0001 (pgcrypto). Idempotent: safe to re-run.
-- Applied: NOT APPLIED (written 2026-09-02, security-hardened 2026-11-15 — S1).
--
-- S1 FIX (AGENTS.awards.md §5): the original `profiles_update_own` policy let any
-- signed-in user set their own `role` / `org_id` (tenant takeover). Now:
--   * New auth users get a profile with role = NULL and org_id = NULL → no access.
--   * Users may update ONLY their own non-privileged columns (display_name).
--   * A BEFORE UPDATE trigger rejects role/org_id changes unless the caller is a
--     privileged DB role (service_role / postgres / a SECURITY DEFINER function)
--     or an `owner` of the SAME org acting on a member of that org.
--   * Staff join an org exclusively through `staff_invites` + accept_staff_invite().
--   * Roles extended to owner | committee | editor | media (L10).
--
-- Also turn OFF public sign-ups in the Supabase dashboard (Auth → Providers →
-- Email → "Allow new users to sign up" = off). Staff auth users are created by
-- the server with auth.admin.inviteUserByEmail(); the profile row still starts
-- with no role, and only accept_staff_invite() grants one.

create extension if not exists "pgcrypto";

-- ── Organizations ───────────────────────────────────────────────────────────
-- One row per white-label deployment.
create table if not exists public.organizations (
  id               uuid primary key default gen_random_uuid(),
  slug             text not null unique,
  name             text not null,
  config_overrides jsonb,
  created_at       timestamptz not null default now()
);

alter table public.organizations enable row level security;

-- ── Profiles ────────────────────────────────────────────────────────────────
-- One row per auth.users user, created by trigger on signup with NO role/org.
-- IMPORTANT: policies on this table MUST NOT query profiles directly (infinite
-- recursion). Use the security-definer helpers below.
create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  org_id       uuid references public.organizations(id),
  role         text,
  display_name text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- Converge older drafts of this table (role was NOT NULL DEFAULT 'editor').
alter table public.profiles alter column role drop not null;
alter table public.profiles alter column role drop default;
alter table public.profiles add column if not exists updated_at timestamptz not null default now();
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role is null or role in ('owner', 'committee', 'editor', 'media'));
-- A role without an org (or vice versa) is meaningless; keep them paired.
alter table public.profiles drop constraint if exists profiles_role_org_pair;
alter table public.profiles add constraint profiles_role_org_pair
  check ((role is null) = (org_id is null));

alter table public.profiles enable row level security;

-- ── Generic updated_at trigger fn (reused by later migrations) ──────────────
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists profiles_set_updated_at on public.profiles;
create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

-- ── Security-definer helpers ────────────────────────────────────────────────
-- Bypass RLS so policies can resolve the caller's org/role without recursion.
-- `set search_path` is a security requirement on SECURITY DEFINER functions.
-- auth.uid() is wrapped in a subselect so it is evaluated once per statement.
create or replace function public.current_org_id()
returns uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select org_id from public.profiles where id = (select auth.uid())
$$;

create or replace function public.current_role_name()
returns text
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select role from public.profiles
  where id = (select auth.uid()) and org_id is not null
$$;

-- True when the current DB role is privileged (service_role key, postgres,
-- or a SECURITY DEFINER function owned by postgres). `authenticated` / `anon`
-- are the only roles PostgREST uses for end-user JWTs.
create or replace function public.is_privileged_caller()
returns boolean
language sql
stable
set search_path = public, pg_temp
as $$
  select current_user not in ('authenticated', 'anon')
$$;

revoke all on function public.current_org_id() from public, anon;
revoke all on function public.current_role_name() from public, anon;
revoke all on function public.is_privileged_caller() from public, anon;
grant execute on function public.current_org_id() to authenticated, service_role;
grant execute on function public.current_role_name() to authenticated, service_role;
grant execute on function public.is_privileged_caller() to authenticated, service_role;

-- ── Organization policies ───────────────────────────────────────────────────
drop policy if exists orgs_read_own on public.organizations;
create policy orgs_read_own on public.organizations
  for select to authenticated
  using (id = (select public.current_org_id()));

drop policy if exists orgs_owner_update on public.organizations;
create policy orgs_owner_update on public.organizations
  for update to authenticated
  using (id = (select public.current_org_id()) and (select public.current_role_name()) = 'owner')
  with check (id = (select public.current_org_id()) and (select public.current_role_name()) = 'owner');

-- ── Profile policies ────────────────────────────────────────────────────────
drop policy if exists profiles_read_own on public.profiles;
create policy profiles_read_own on public.profiles
  for select to authenticated
  using (id = (select auth.uid()));

drop policy if exists profiles_read_own_org on public.profiles;
create policy profiles_read_own_org on public.profiles
  for select to authenticated
  using (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) is not null
  );

-- Self-update: row must be your own before AND after. Column-level protection
-- of role/org_id is enforced by profiles_guard_privileged_columns() below
-- (RLS cannot compare OLD vs NEW).
drop policy if exists profiles_update_own on public.profiles;
create policy profiles_update_own on public.profiles
  for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- Owners manage members of their own org (role changes / removal from org).
-- The guard trigger restricts what an owner may set.
drop policy if exists profiles_owner_manage on public.profiles;
drop policy if exists profiles_owner_update on public.profiles;
create policy profiles_owner_update on public.profiles
  for update to authenticated
  using (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) = 'owner'
  )
  with check (
    (org_id is null or org_id = (select public.current_org_id()))
    and (select public.current_role_name()) = 'owner'
  );
-- No INSERT / DELETE policies: rows are created by handle_new_user() and
-- removed by the auth.users cascade. Owners "remove" staff by clearing role+org.

-- ── Guard trigger: role / org_id are privileged columns ─────────────────────
-- SECURITY INVOKER on purpose: current_user must be the role that issued the
-- UPDATE (`authenticated` for a JWT caller; `postgres` inside the
-- accept_staff_invite() definer function; `service_role` for the server).
create or replace function public.profiles_guard_privileged_columns()
returns trigger
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_caller_role text;
  v_caller_org  uuid;
  v_owner_count int;
begin
  if new.id is distinct from old.id then
    raise exception 'profile_id_immutable' using errcode = '42501';
  end if;

  if new.role is not distinct from old.role and new.org_id is not distinct from old.org_id then
    return new;  -- non-privileged change (display_name etc.)
  end if;

  -- service_role / postgres / SECURITY DEFINER callers (accept_staff_invite).
  if public.is_privileged_caller() then
    return new;
  end if;

  v_caller_role := public.current_role_name();
  v_caller_org  := public.current_org_id();

  if v_caller_role is distinct from 'owner'
     or old.org_id is distinct from v_caller_org then
    raise exception 'forbidden_privileged_column'
      using errcode = '42501',
            hint = 'Only an owner of the same org (or the service role) may change role/org_id.';
  end if;

  -- Owner may keep the member in the org (role change) or remove them (both NULL).
  if new.org_id is not null and new.org_id is distinct from v_caller_org then
    raise exception 'forbidden_cross_org_move' using errcode = '42501';
  end if;

  -- Never leave an org without an owner.
  if old.role = 'owner' and new.role is distinct from 'owner' then
    select count(*) into v_owner_count
    from public.profiles
    where org_id = old.org_id and role = 'owner' and id <> old.id;
    if v_owner_count = 0 then
      raise exception 'last_owner' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists profiles_guard_privileged_columns on public.profiles;
create trigger profiles_guard_privileged_columns
  before update on public.profiles
  for each row execute function public.profiles_guard_privileged_columns();

-- ── Auto-create profile on signup (NO role, NO org) ─────────────────────────
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  insert into public.profiles (id, display_name, role, org_id)
  values (new.id, new.raw_user_meta_data->>'display_name', null, null)
  on conflict (id) do nothing;
  return new;
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- ── Staff invites ───────────────────────────────────────────────────────────
-- Flow: owner (Backstage) → server generates a random token (≥32 bytes,
-- base64url), stores token_hash = lower(hex(sha256(token))), emails the link
-- (auth.admin.inviteUserByEmail or magic link). The invitee signs in, then the
-- app calls accept_staff_invite(token) with the USER's JWT.
create table if not exists public.staff_invites (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  email       text not null,
  role        text not null check (role in ('owner', 'committee', 'editor', 'media')),
  token_hash  text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  expires_at  timestamptz not null default (now() + interval '7 days'),
  accepted_at timestamptz,
  accepted_by uuid references public.profiles(id) on delete set null,
  revoked_at  timestamptz,
  invited_by  uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  constraint staff_invites_email_lower check (email = lower(email))
);

alter table public.staff_invites enable row level security;

create index if not exists staff_invites_org_idx on public.staff_invites (org_id, created_at desc);
create index if not exists staff_invites_email_idx on public.staff_invites (email);
create index if not exists staff_invites_invited_by_idx on public.staff_invites (invited_by);
create index if not exists staff_invites_accepted_by_idx on public.staff_invites (accepted_by);

drop policy if exists staff_invites_owner_read on public.staff_invites;
create policy staff_invites_owner_read on public.staff_invites
  for select to authenticated
  using (org_id = (select public.current_org_id()) and (select public.current_role_name()) = 'owner');

drop policy if exists staff_invites_owner_insert on public.staff_invites;
create policy staff_invites_owner_insert on public.staff_invites
  for insert to authenticated
  with check (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) = 'owner'
    and invited_by = (select auth.uid())
    and accepted_at is null
    and accepted_by is null
  );

-- Owners may revoke (set revoked_at) — not accept on someone's behalf.
drop policy if exists staff_invites_owner_update on public.staff_invites;
create policy staff_invites_owner_update on public.staff_invites
  for update to authenticated
  using (org_id = (select public.current_org_id()) and (select public.current_role_name()) = 'owner')
  with check (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) = 'owner'
    and accepted_at is null
  );

drop policy if exists staff_invites_owner_delete on public.staff_invites;
create policy staff_invites_owner_delete on public.staff_invites
  for delete to authenticated
  using (org_id = (select public.current_org_id()) and (select public.current_role_name()) = 'owner');

revoke all on public.staff_invites from anon;

-- ── accept_staff_invite(token) ──────────────────────────────────────────────
-- Called with the invitee's JWT. Matches token hash + the caller's auth email.
-- Errors (message): not_authenticated | invalid_invite | already_in_other_org
create or replace function public.accept_staff_invite(token text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid    uuid := auth.uid();
  v_email  text;
  v_invite public.staff_invites%rowtype;
  v_prof   public.profiles%rowtype;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;

  select lower(email) into v_email from auth.users where id = v_uid;
  if v_email is null or token is null or length(token) < 16 then
    raise exception 'invalid_invite' using errcode = 'P0001';
  end if;

  select * into v_invite
  from public.staff_invites
  where token_hash = encode(sha256(convert_to(token, 'UTF8')), 'hex')
    and accepted_at is null
    and revoked_at is null
    and expires_at > now()
    and email = v_email
  for update;

  if not found then
    raise exception 'invalid_invite' using errcode = 'P0001';
  end if;

  select * into v_prof from public.profiles where id = v_uid for update;
  if found and v_prof.org_id is not null and v_prof.org_id <> v_invite.org_id then
    raise exception 'already_in_other_org' using errcode = 'P0001';
  end if;

  insert into public.profiles (id, org_id, role)
  values (v_uid, v_invite.org_id, v_invite.role)
  on conflict (id) do update
    set org_id = excluded.org_id,
        role   = excluded.role;

  update public.staff_invites
     set accepted_at = now(), accepted_by = v_uid
   where id = v_invite.id;

  return jsonb_build_object(
    'org_id', v_invite.org_id,
    'role',   v_invite.role,
    'invite_id', v_invite.id
  );
end;
$$;

revoke all on function public.accept_staff_invite(text) from public, anon;
grant execute on function public.accept_staff_invite(text) to authenticated, service_role;

-- ── Grants hygiene ──────────────────────────────────────────────────────────
-- Supabase default privileges grant table access to anon; RLS already blocks
-- rows, but anon has no business here at all.
revoke all on public.organizations from anon;
revoke all on public.profiles from anon;

-- ── Indexes ─────────────────────────────────────────────────────────────────
create index if not exists profiles_org_id_idx on public.profiles (org_id);
-- organizations.slug already has a unique index from the UNIQUE constraint.
