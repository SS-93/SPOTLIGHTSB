-- Denver Spotlight — Migration 0008
-- Awards core: seasons, categories, participants, verification codes, nominee
-- profiles, nominations, nomination categories, candidate timeline, status
-- tokens, public views and the nomination RPCs.
-- Depends on: 0003 (orgs/profiles/helpers), 0007 (audit_log, write_audit)
-- Idempotent: safe to re-run.
-- Applied: NOT APPLIED (written 2026-11-15, Phase 2.B).
--
-- ACCESS MODEL
--   anon          : NO table access. Only the views public_seasons /
--                   public_categories (non-draft seasons only).
--   staff (JWT)   : owner/committee read+update; editor read; media nothing.
--                   participants / verification_codes: owner/committee READ only.
--                   Status changes ONLY via transition_nomination() (trigger-enforced).
--   service_role  : the Next.js server. Calls the RPCs below after it has
--                   verified the participant (email/SMS code) or staff session.
--
-- HASHING CONTRACT (computed by the app server; the DB only stores them)
--   participants.email_hash / phone_hash, verification_codes.target_hash
--       = hex(HMAC-SHA256(PARTICIPANT_HASH_SECRET, normalized email | E.164 phone))
--   *.ip_hash = hex(HMAC-SHA256(IP_HASH_SECRET, ip))
--   verification_codes.code_hash = hex(HMAC-SHA256(VERIFY_CODE_SECRET, ...)) or
--       the literal 'provider-managed' when Twilio Verify owns the code
--   status_tokens.token_hash / staff_invites.token_hash
--       = lower hex SHA-256 of the raw random token (≥32 bytes, base64url)
--
-- TIMELINE CHOICE: a dedicated `nomination_events` table (candidate-safe:
--   status, public_note, at) instead of reusing audit_log. audit_log is
--   staff-only and carries staff notes, actor ids and IP hashes; projecting a
--   separate safe table avoids ever filtering secrets out at read time.
--
-- ONE LIVE SEASON: a partial unique index allows at most one season per org in
--   nominations | review | voting at a time. draft / closed / results unbounded.

-- ── Shared helpers ──────────────────────────────────────────────────────────
create or replace function public.slugify(p text)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select coalesce(
    nullif(btrim(regexp_replace(lower(coalesce(p, '')), '[^a-z0-9]+', '-', 'g'), '-'), ''),
    'nominee'
  )
$$;

-- ── seasons ─────────────────────────────────────────────────────────────────
create table if not exists public.seasons (
  id                    uuid primary key default gen_random_uuid(),
  org_id                uuid not null references public.organizations(id) on delete cascade,
  year                  int  not null check (year between 2000 and 2100),
  name                  text not null,
  slug                  text not null check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  status                text not null default 'draft'
                          check (status in ('draft', 'nominations', 'review', 'voting', 'closed', 'results')),
  nominations_open_at   timestamptz,
  nominations_close_at  timestamptz,
  voting_open_at        timestamptz,
  voting_close_at       timestamptz,
  ceremony_at           timestamptz,
  results_published_at  timestamptz,
  rules                 jsonb not null default '{
    "votes_per_category": 1,
    "vote_frequency": "once",
    "allow_self_vote": true,
    "require_email": true,
    "require_sms": true,
    "max_categories_per_nomination": 3,
    "max_work_images": 3,
    "nominations_require_review": true
  }'::jsonb check (jsonb_typeof(rules) = 'object'),
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  constraint seasons_org_slug_key unique (org_id, slug),
  constraint seasons_id_org_key unique (id, org_id),
  constraint seasons_nom_window check (nominations_open_at is null or nominations_close_at is null or nominations_open_at < nominations_close_at),
  constraint seasons_vote_window check (voting_open_at is null or voting_close_at is null or voting_open_at < voting_close_at)
);

create unique index if not exists seasons_one_live_per_org
  on public.seasons (org_id) where status in ('nominations', 'review', 'voting');
create index if not exists seasons_org_status_idx on public.seasons (org_id, status);

-- ── award_categories ────────────────────────────────────────────────────────
create table if not exists public.award_categories (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null,
  season_id   uuid not null,
  name        text not null,
  slug        text not null check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  description text,
  eligibility text,
  sort_order  int  not null default 0,
  is_open     boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint award_categories_season_slug_key unique (season_id, slug),
  constraint award_categories_id_org_key unique (id, org_id),
  constraint award_categories_season_fkey foreign key (season_id, org_id)
    references public.seasons (id, org_id) on delete cascade
);

create index if not exists award_categories_org_idx on public.award_categories (org_id);
create index if not exists award_categories_season_sort_idx on public.award_categories (season_id, sort_order);

-- ── participants (one public identity: candidates AND voters, L5) ───────────
create table if not exists public.participants (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null references public.organizations(id) on delete cascade,
  email              text not null,
  email_normalized   text not null,
  email_hash         text not null,
  phone_e164         text check (phone_e164 is null or phone_e164 ~ '^\+[1-9][0-9]{6,14}$'),
  phone_hash         text,
  display_name       text,
  email_verified_at  timestamptz,
  phone_verified_at  timestamptz,
  first_ip_hash      text,
  last_ip_hash       text,
  flags              text[] not null default '{}',
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint participants_org_email_hash_key unique (org_id, email_hash),
  constraint participants_id_org_key unique (id, org_id)
);

create unique index if not exists participants_org_phone_hash_key
  on public.participants (org_id, phone_hash) where phone_hash is not null;

-- ── verification_codes ──────────────────────────────────────────────────────
-- Written/consumed by the server (service_role) only. Middleware contract:
-- org_id, channel, target_hash, purpose, code_hash, expires_at, attempts,
-- max_attempts, consumed_at, ip_hash, created_at (+ optional participant_id).
create table if not exists public.verification_codes (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null references public.organizations(id) on delete cascade,
  participant_id uuid,
  channel        text not null check (channel in ('email', 'sms')),
  target_hash    text not null,
  purpose        text not null check (purpose in ('nominate', 'vote', 'lobby')),
  code_hash      text not null,
  expires_at     timestamptz not null,
  attempts       int not null default 0 check (attempts >= 0),
  max_attempts   int not null default 5 check (max_attempts > 0),
  consumed_at    timestamptz,
  ip_hash        text,
  created_at     timestamptz not null default now(),
  constraint verification_codes_participant_fkey foreign key (participant_id, org_id)
    references public.participants (id, org_id) on delete cascade
);

create index if not exists verification_codes_target_idx
  on public.verification_codes (target_hash, purpose, created_at desc);
create index if not exists verification_codes_org_idx on public.verification_codes (org_id);
create index if not exists verification_codes_participant_idx on public.verification_codes (participant_id);
create index if not exists verification_codes_expires_idx on public.verification_codes (expires_at);

-- ── nominee_profiles ────────────────────────────────────────────────────────
-- One profile per participant per org (self-nomination, D3). Slug is stable once
-- minted so public URLs don't break when the display name is edited.
create table if not exists public.nominee_profiles (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null,
  participant_id uuid not null,
  display_name   text not null check (length(display_name) between 1 and 120),
  slug           text not null check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  discipline     text,
  bio            text check (bio is null or length(bio) <= 5000),
  pronouns       text,
  city           text,
  photo_path     text,          -- nominee-uploads key
  links          jsonb not null default '[]'::jsonb check (jsonb_typeof(links) = 'array'),
  consent_public boolean not null default false,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  constraint nominee_profiles_org_slug_key unique (org_id, slug),
  constraint nominee_profiles_org_participant_key unique (org_id, participant_id),
  constraint nominee_profiles_id_org_key unique (id, org_id),
  constraint nominee_profiles_participant_fkey foreign key (participant_id, org_id)
    references public.participants (id, org_id) on delete cascade
);

create index if not exists nominee_profiles_participant_idx on public.nominee_profiles (participant_id);

-- ── nominations ─────────────────────────────────────────────────────────────
create table if not exists public.nominations (
  id                          uuid primary key default gen_random_uuid(),
  org_id                      uuid not null,
  season_id                   uuid not null,
  nominee_profile_id          uuid not null,
  nominated_by_participant_id uuid not null,
  status                      text not null default 'submitted'
                                check (status in ('submitted', 'under_review', 'needs_info', 'finalist', 'rejected', 'withdrawn')),
  public_note                 text,      -- shown to the candidate
  staff_notes                 text,      -- NEVER shown to the candidate
  reviewed_by                 uuid references public.profiles(id) on delete set null,
  reviewed_at                 timestamptz,
  submitted_at                timestamptz not null default now(),
  updated_at                  timestamptz not null default now(),
  work_images                 text[] not null default '{}' check (cardinality(work_images) <= 10),
  constraint nominations_id_org_key unique (id, org_id),
  constraint nominations_season_fkey foreign key (season_id, org_id)
    references public.seasons (id, org_id),
  constraint nominations_profile_fkey foreign key (nominee_profile_id, org_id)
    references public.nominee_profiles (id, org_id) on delete cascade,
  constraint nominations_nominator_fkey foreign key (nominated_by_participant_id, org_id)
    references public.participants (id, org_id) on delete cascade
);

-- One active (non-withdrawn) nomination per nominee per season.
create unique index if not exists nominations_one_active_per_season
  on public.nominations (season_id, nominee_profile_id) where status <> 'withdrawn';
create index if not exists nominations_org_season_status_idx on public.nominations (org_id, season_id, status);
create index if not exists nominations_season_idx on public.nominations (season_id);
create index if not exists nominations_profile_idx on public.nominations (nominee_profile_id);
create index if not exists nominations_nominator_idx on public.nominations (nominated_by_participant_id);
create index if not exists nominations_reviewed_by_idx on public.nominations (reviewed_by);

-- ── nomination_categories ───────────────────────────────────────────────────
create table if not exists public.nomination_categories (
  nomination_id uuid not null references public.nominations(id) on delete cascade,
  category_id   uuid not null references public.award_categories(id),
  status        text not null default 'pending' check (status in ('pending', 'finalist', 'rejected')),
  primary key (nomination_id, category_id)
);

create index if not exists nomination_categories_category_idx on public.nomination_categories (category_id, status);

-- ── nomination_events (candidate-safe timeline) ─────────────────────────────
create table if not exists public.nomination_events (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null,
  nomination_id uuid not null,
  from_status   text,
  to_status     text not null,
  public_note   text,
  actor_type    text not null check (actor_type in ('staff', 'participant', 'system')),
  created_at    timestamptz not null default now(),
  constraint nomination_events_nomination_fkey foreign key (nomination_id, org_id)
    references public.nominations (id, org_id) on delete cascade
);

create index if not exists nomination_events_nomination_idx on public.nomination_events (nomination_id, created_at);
create index if not exists nomination_events_org_idx on public.nomination_events (org_id);

-- ── status_tokens (L7) ──────────────────────────────────────────────────────
create table if not exists public.status_tokens (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null,
  nomination_id uuid not null,
  token_hash    text not null unique check (token_hash ~ '^[0-9a-f]{64}$'),
  expires_at    timestamptz,
  revoked_at    timestamptz,
  last_used_at  timestamptz,
  created_at    timestamptz not null default now(),
  constraint status_tokens_nomination_fkey foreign key (nomination_id, org_id)
    references public.nominations (id, org_id) on delete cascade
);

create index if not exists status_tokens_nomination_idx on public.status_tokens (nomination_id);
create index if not exists status_tokens_org_idx on public.status_tokens (org_id);

-- ── updated_at triggers ─────────────────────────────────────────────────────
do $$
declare t text;
begin
  foreach t in array array['seasons', 'award_categories', 'participants', 'nominee_profiles', 'nominations'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()',
                   t || '_set_updated_at', t);
  end loop;
end $$;

-- ── Integrity triggers ──────────────────────────────────────────────────────
-- A nomination's categories must belong to the nomination's season.
create or replace function public.nomination_categories_same_season()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not exists (
    select 1
    from public.nominations n
    join public.award_categories c on c.season_id = n.season_id and c.org_id = n.org_id
    where n.id = new.nomination_id and c.id = new.category_id
  ) then
    raise exception 'invalid_category' using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function public.nomination_categories_same_season() from public, anon, authenticated;

drop trigger if exists nomination_categories_same_season on public.nomination_categories;
create trigger nomination_categories_same_season
  before insert or update on public.nomination_categories
  for each row execute function public.nomination_categories_same_season();

-- Staff JWTs may edit notes etc. directly, but status/identity columns only
-- change through the RPCs (which run as service_role).
create or replace function public.nominations_guard_columns()
returns trigger
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
begin
  if public.is_privileged_caller() then
    return new;
  end if;
  if new.status is distinct from old.status
     or new.org_id is distinct from old.org_id
     or new.season_id is distinct from old.season_id
     or new.nominee_profile_id is distinct from old.nominee_profile_id
     or new.nominated_by_participant_id is distinct from old.nominated_by_participant_id
     or new.submitted_at is distinct from old.submitted_at
     or new.reviewed_by is distinct from old.reviewed_by
     or new.reviewed_at is distinct from old.reviewed_at then
    raise exception 'use_transition_rpc' using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists nominations_guard_columns on public.nominations;
create trigger nominations_guard_columns
  before update on public.nominations
  for each row execute function public.nominations_guard_columns();

-- Profiles: staff may fix typos, not re-home a profile.
create or replace function public.nominee_profiles_guard_columns()
returns trigger
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
begin
  if public.is_privileged_caller() then
    return new;
  end if;
  if new.org_id is distinct from old.org_id or new.participant_id is distinct from old.participant_id then
    raise exception 'forbidden_column' using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists nominee_profiles_guard_columns on public.nominee_profiles;
create trigger nominee_profiles_guard_columns
  before update on public.nominee_profiles
  for each row execute function public.nominee_profiles_guard_columns();

-- ── RLS ─────────────────────────────────────────────────────────────────────
alter table public.seasons               enable row level security;
alter table public.award_categories      enable row level security;
alter table public.participants          enable row level security;
alter table public.verification_codes    enable row level security;
alter table public.nominee_profiles      enable row level security;
alter table public.nominations           enable row level security;
alter table public.nomination_categories enable row level security;
alter table public.nomination_events     enable row level security;
alter table public.status_tokens         enable row level security;

-- seasons
drop policy if exists seasons_staff_read on public.seasons;
create policy seasons_staff_read on public.seasons
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee', 'editor'));

drop policy if exists seasons_staff_write on public.seasons;
create policy seasons_staff_write on public.seasons
  for all to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'))
  with check (org_id = (select public.current_org_id())
              and (select public.current_role_name()) in ('owner', 'committee'));

-- award_categories
drop policy if exists award_categories_staff_read on public.award_categories;
create policy award_categories_staff_read on public.award_categories
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee', 'editor'));

drop policy if exists award_categories_staff_write on public.award_categories;
create policy award_categories_staff_write on public.award_categories
  for all to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'))
  with check (org_id = (select public.current_org_id())
              and (select public.current_role_name()) in ('owner', 'committee'));

-- participants (PII): owner/committee read only
drop policy if exists participants_staff_read on public.participants;
create policy participants_staff_read on public.participants
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'));

-- verification_codes: owner/committee read only (no staff writes)
drop policy if exists verification_codes_staff_read on public.verification_codes;
create policy verification_codes_staff_read on public.verification_codes
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'));

-- nominee_profiles
drop policy if exists nominee_profiles_staff_read on public.nominee_profiles;
create policy nominee_profiles_staff_read on public.nominee_profiles
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee', 'editor'));

drop policy if exists nominee_profiles_staff_update on public.nominee_profiles;
create policy nominee_profiles_staff_update on public.nominee_profiles
  for update to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'))
  with check (org_id = (select public.current_org_id())
              and (select public.current_role_name()) in ('owner', 'committee'));

-- nominations: read owner/committee/editor; update (non-status) owner/committee.
-- No INSERT/DELETE for JWT roles: created by submit_nomination(); never deleted
-- (withdraw/reject instead).
drop policy if exists nominations_staff_read on public.nominations;
create policy nominations_staff_read on public.nominations
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee', 'editor'));

drop policy if exists nominations_staff_update on public.nominations;
create policy nominations_staff_update on public.nominations
  for update to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'))
  with check (org_id = (select public.current_org_id())
              and (select public.current_role_name()) in ('owner', 'committee'));

-- nomination_categories: read via parent nomination (statuses change via RPC)
drop policy if exists nomination_categories_staff_read on public.nomination_categories;
create policy nomination_categories_staff_read on public.nomination_categories
  for select to authenticated
  using (exists (
    select 1 from public.nominations n
    where n.id = nomination_id
      and n.org_id = (select public.current_org_id())
      and (select public.current_role_name()) in ('owner', 'committee', 'editor')
  ));

-- nomination_events
drop policy if exists nomination_events_staff_read on public.nomination_events;
create policy nomination_events_staff_read on public.nomination_events
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee', 'editor'));

-- status_tokens: no JWT access at all (service_role only).

-- ── Grants ──────────────────────────────────────────────────────────────────
revoke all on public.seasons, public.award_categories, public.participants,
  public.verification_codes, public.nominee_profiles, public.nominations,
  public.nomination_categories, public.nomination_events, public.status_tokens
  from anon;
revoke all on public.status_tokens from authenticated;
revoke insert, update, delete on public.participants, public.verification_codes,
  public.nomination_categories, public.nomination_events from authenticated;
revoke insert, delete on public.nominations, public.nominee_profiles from authenticated;
grant select, insert, update, delete on public.seasons, public.award_categories,
  public.participants, public.verification_codes, public.nominee_profiles,
  public.nominations, public.nomination_categories, public.nomination_events,
  public.status_tokens to service_role;

-- ── Public views (anon-safe, non-draft seasons only) ────────────────────────
-- security_invoker = false is DELIBERATE: anon has no table grants; the view
-- (owned by postgres) exposes a fixed, filtered column list only.
create or replace view public.public_seasons
with (security_invoker = false)
as
select s.id, s.org_id, o.slug as org_slug, s.year, s.name, s.slug, s.status,
       s.nominations_open_at, s.nominations_close_at,
       s.voting_open_at, s.voting_close_at,
       s.ceremony_at, s.results_published_at, s.rules
from public.seasons s
join public.organizations o on o.id = s.org_id
where s.status <> 'draft';

create or replace view public.public_categories
with (security_invoker = false)
as
select c.id, c.org_id, o.slug as org_slug, c.season_id, s.slug as season_slug,
       c.name, c.slug, c.description, c.eligibility, c.sort_order, c.is_open
from public.award_categories c
join public.seasons s       on s.id = c.season_id
join public.organizations o on o.id = c.org_id
where s.status <> 'draft';

revoke all on public.public_seasons, public.public_categories from public;
grant select on public.public_seasons, public.public_categories to anon, authenticated, service_role;

-- ═══════════════════════════════════════════════════════════════════════════
-- RPCs — SECURITY INVOKER, service_role only. Errors are raised with
-- SQLSTATE P0001 and MESSAGE = a stable snake_case code (see Leap Note).
-- ═══════════════════════════════════════════════════════════════════════════

-- ── upsert_participant (convenience for the verify flow) ────────────────────
create or replace function public.upsert_participant(
  p_org              uuid,
  p_email            text,
  p_email_normalized text,
  p_email_hash       text,
  p_phone_e164       text    default null,
  p_phone_hash       text    default null,
  p_display_name     text    default null,
  p_ip_hash          text    default null,
  p_email_verified   boolean default false,
  p_phone_verified   boolean default false
) returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_id      uuid;
  v_created boolean := false;
  v_other   uuid;
begin
  if p_org is null or p_email_hash is null or p_email_normalized is null or p_email is null then
    raise exception 'invalid_participant' using errcode = 'P0001';
  end if;

  if p_phone_hash is not null then
    select id into v_other from public.participants
    where org_id = p_org and phone_hash = p_phone_hash and email_hash <> p_email_hash;
    if found then
      raise exception 'phone_in_use' using errcode = 'P0001';
    end if;
  end if;

  select id into v_id from public.participants
  where org_id = p_org and email_hash = p_email_hash
  for update;

  if not found then
    insert into public.participants (org_id, email, email_normalized, email_hash, phone_e164, phone_hash,
                                     display_name, email_verified_at, phone_verified_at, first_ip_hash, last_ip_hash)
    values (p_org, p_email, p_email_normalized, p_email_hash, p_phone_e164, p_phone_hash, p_display_name,
            case when p_email_verified then now() end,
            case when p_phone_verified and p_phone_hash is not null then now() end,
            p_ip_hash, p_ip_hash)
    on conflict (org_id, email_hash) do nothing
    returning id into v_id;
    v_created := v_id is not null;
    if v_id is null then
      select id into v_id from public.participants where org_id = p_org and email_hash = p_email_hash;
    end if;
  end if;

  if not v_created then
    update public.participants p set
      email             = p_email,
      email_normalized  = p_email_normalized,
      display_name      = coalesce(p_display_name, p.display_name),
      phone_e164        = coalesce(p_phone_e164, p.phone_e164),
      phone_verified_at = case
                            when p_phone_hash is not null and p_phone_hash is distinct from p.phone_hash
                              then case when p_phone_verified then now() end
                            when p_phone_verified then coalesce(p.phone_verified_at, now())
                            else p.phone_verified_at
                          end,
      phone_hash        = coalesce(p_phone_hash, p.phone_hash),
      email_verified_at = case when p_email_verified then coalesce(p.email_verified_at, now()) else p.email_verified_at end,
      last_ip_hash      = coalesce(p_ip_hash, p.last_ip_hash)
    where p.id = v_id;
  end if;

  return jsonb_build_object('participant_id', v_id, 'created', v_created);
exception
  when unique_violation then
    raise exception 'phone_in_use' using errcode = 'P0001';
end;
$$;

-- ── submit_nomination ───────────────────────────────────────────────────────
create or replace function public.submit_nomination(
  p_org          uuid,
  p_season       uuid,
  p_participant  uuid,
  p_profile      jsonb,
  p_category_ids uuid[],
  p_work_images  text[],
  p_token_hash   text
) returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_season     public.seasons%rowtype;
  v_part       public.participants%rowtype;
  v_max_cats   int;
  v_max_imgs   int;
  v_review     boolean;
  v_cats       uuid[];
  v_imgs       text[];
  v_prefix     text;
  v_display    text;
  v_bio        text;
  v_links      jsonb;
  v_photo      text;
  v_profile_id uuid;
  v_slug       text;
  v_base       text;
  v_n          int := 1;
  v_nom_id     uuid;
  v_status     text;
  v_cat_status text;
begin
  -- Season: exists, belongs to org, open for nominations right now.
  select * into v_season from public.seasons where id = p_season and org_id = p_org for share;
  if not found then
    raise exception 'season_not_found' using errcode = 'P0001';
  end if;
  if v_season.status <> 'nominations'
     or (v_season.nominations_open_at  is not null and now() <  v_season.nominations_open_at)
     or (v_season.nominations_close_at is not null and now() >= v_season.nominations_close_at) then
    raise exception 'season_closed' using errcode = 'P0001';
  end if;

  v_max_cats := coalesce((v_season.rules->>'max_categories_per_nomination')::int, 3);
  v_max_imgs := coalesce((v_season.rules->>'max_work_images')::int, 3);
  v_review   := coalesce((v_season.rules->>'nominations_require_review')::boolean, true);

  -- Participant: exists in org, verified, not blocked.
  select * into v_part from public.participants where id = p_participant and org_id = p_org;
  if not found then
    raise exception 'participant_not_found' using errcode = 'P0001';
  end if;
  if v_part.email_verified_at is null then
    raise exception 'participant_unverified' using errcode = 'P0001';
  end if;
  if 'blocked' = any(v_part.flags) then
    raise exception 'participant_blocked' using errcode = 'P0001';
  end if;

  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'invalid_token_hash' using errcode = 'P0001';
  end if;

  -- Categories.
  select coalesce(array_agg(distinct c), '{}') into v_cats
  from unnest(coalesce(p_category_ids, '{}'::uuid[])) as c where c is not null;
  if cardinality(v_cats) = 0 then
    raise exception 'no_categories' using errcode = 'P0001';
  end if;
  if cardinality(v_cats) > v_max_cats then
    raise exception 'too_many_categories' using errcode = 'P0001';
  end if;
  if exists (
    select 1 from unnest(v_cats) as c
    where not exists (select 1 from public.award_categories ac
                      where ac.id = c and ac.season_id = p_season and ac.org_id = p_org)
  ) then
    raise exception 'invalid_category' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.award_categories where id = any(v_cats) and not is_open) then
    raise exception 'category_closed' using errcode = 'P0001';
  end if;

  -- Work images: nominee-uploads keys under {org}/{season}/{participant}/.
  v_prefix := p_org::text || '/' || p_season::text || '/' || p_participant::text || '/';
  select coalesce(array_agg(distinct x), '{}') into v_imgs
  from unnest(coalesce(p_work_images, '{}'::text[])) as x;
  if array_position(v_imgs, null) is not null then
    raise exception 'invalid_image_path' using errcode = 'P0001';
  end if;
  if cardinality(v_imgs) > v_max_imgs then
    raise exception 'too_many_images' using errcode = 'P0001';
  end if;
  if exists (
    select 1 from unnest(v_imgs) as x
    where left(x, length(v_prefix)) <> v_prefix
       or position('..' in x) > 0
       or x !~* '\.(jpe?g|png|webp|avif)$'
  ) then
    raise exception 'invalid_image_path' using errcode = 'P0001';
  end if;

  -- Profile payload.
  if p_profile is null or jsonb_typeof(p_profile) <> 'object' then
    raise exception 'invalid_profile' using errcode = 'P0001';
  end if;
  v_display := btrim(p_profile->>'display_name');
  if v_display is null or length(v_display) not between 1 and 120 then
    raise exception 'invalid_profile' using errcode = 'P0001';
  end if;
  v_bio := nullif(btrim(p_profile->>'bio'), '');
  if v_bio is not null and length(v_bio) > 5000 then
    raise exception 'invalid_profile' using errcode = 'P0001';
  end if;
  v_links := coalesce(p_profile->'links', '[]'::jsonb);
  if jsonb_typeof(v_links) <> 'array' or jsonb_array_length(v_links) > 10
     or exists (select 1 from jsonb_array_elements(v_links) e
                where jsonb_typeof(e) <> 'object'
                   or coalesce(e->>'url', '') !~* '^https?://[^\s]+$'
                   or length(e->>'url') > 500) then
    raise exception 'invalid_links' using errcode = 'P0001';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('label', left(coalesce(e->>'label', ''), 60), 'url', e->>'url')), '[]'::jsonb)
    into v_links from jsonb_array_elements(v_links) e;
  v_photo := nullif(btrim(p_profile->>'photo_path'), '');
  if v_photo is not null and (left(v_photo, length(v_prefix)) <> v_prefix or position('..' in v_photo) > 0) then
    raise exception 'invalid_image_path' using errcode = 'P0001';
  end if;

  -- Fast duplicate check by nominator (D3: self only for now).
  if exists (select 1 from public.nominations
             where season_id = p_season and nominated_by_participant_id = p_participant
               and status <> 'withdrawn') then
    raise exception 'duplicate_nomination' using errcode = 'P0001';
  end if;

  -- Upsert nominee profile (slug minted once, stable afterwards).
  select id, slug into v_profile_id, v_slug
  from public.nominee_profiles where org_id = p_org and participant_id = p_participant
  for update;

  if not found then
    v_base := left(public.slugify(v_display), 60);
    v_base := btrim(v_base, '-');
    v_slug := v_base;
    while exists (select 1 from public.nominee_profiles where org_id = p_org and slug = v_slug) loop
      v_n := v_n + 1;
      v_slug := v_base || '-' || v_n;
    end loop;
    begin
      insert into public.nominee_profiles (org_id, participant_id, display_name, slug, discipline, bio,
                                           pronouns, city, photo_path, links, consent_public)
      values (p_org, p_participant, v_display, v_slug,
              nullif(btrim(p_profile->>'discipline'), ''), v_bio,
              nullif(btrim(p_profile->>'pronouns'), ''), nullif(btrim(p_profile->>'city'), ''),
              v_photo, v_links, coalesce((p_profile->>'consent_public')::boolean, false))
      returning id into v_profile_id;
    exception when unique_violation then
      raise exception 'slug_conflict_retry' using errcode = 'P0001';
    end;
  else
    update public.nominee_profiles set
      display_name   = v_display,
      discipline     = nullif(btrim(p_profile->>'discipline'), ''),
      bio            = v_bio,
      pronouns       = nullif(btrim(p_profile->>'pronouns'), ''),
      city           = nullif(btrim(p_profile->>'city'), ''),
      photo_path     = coalesce(v_photo, photo_path),
      links          = v_links,
      consent_public = coalesce((p_profile->>'consent_public')::boolean, consent_public)
    where id = v_profile_id;
  end if;

  v_status     := case when v_review then 'submitted' else 'finalist' end;
  v_cat_status := case when v_review then 'pending'   else 'finalist' end;

  begin
    insert into public.nominations (org_id, season_id, nominee_profile_id, nominated_by_participant_id,
                                    status, work_images)
    values (p_org, p_season, v_profile_id, p_participant, v_status, v_imgs)
    returning id into v_nom_id;
  exception when unique_violation then
    raise exception 'duplicate_nomination' using errcode = 'P0001';
  end;

  insert into public.nomination_categories (nomination_id, category_id, status)
  select v_nom_id, c, v_cat_status from unnest(v_cats) as c;

  insert into public.nomination_events (org_id, nomination_id, from_status, to_status, public_note, actor_type)
  values (p_org, v_nom_id, null, v_status, null, 'participant');

  insert into public.status_tokens (org_id, nomination_id, token_hash)
  values (p_org, v_nom_id, p_token_hash);

  perform public.write_audit(
    p_org, 'participant', p_participant, 'nomination.submitted', 'nominations', v_nom_id, null,
    jsonb_build_object('status', v_status, 'season_id', p_season, 'nominee_profile_id', v_profile_id,
                       'category_ids', to_jsonb(v_cats), 'work_images', to_jsonb(v_imgs)),
    v_part.last_ip_hash);

  return jsonb_build_object(
    'nomination_id',      v_nom_id,
    'status',             v_status,
    'nominee_profile_id', v_profile_id,
    'slug',               v_slug,
    'season_id',          p_season,
    'category_ids',       to_jsonb(v_cats)
  );
end;
$$;

-- ── transition_nomination ───────────────────────────────────────────────────
-- Staff (owner/committee of the nomination's org, p_actor = profiles.id):
--   submitted    → under_review | needs_info | finalist | rejected
--   under_review → needs_info | finalist | rejected
--   needs_info   → under_review | withdrawn
--   finalist     → rejected  (owner only)
--   rejected / withdrawn: terminal
--   p_to = current status (non-terminal) = note / category-status update only.
-- Participant (p_actor = participants.id of the nominee or nominator):
--   any non-terminal → withdrawn. Notes/category statuses are ignored.
create or replace function public.transition_nomination(
  p_nomination        uuid,
  p_to                text,
  p_actor             uuid,
  p_public_note       text  default null,
  p_staff_note        text  default null,
  p_category_statuses jsonb default null
) returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_nom        public.nominations%rowtype;
  v_role       text;
  v_actor_type text;
  v_from       text;
  v_ok         boolean;
  v_kv         record;
  v_before_cat jsonb;
  v_after_cat  jsonb;
  v_note_set   boolean := p_public_note is not null;
begin
  if p_to is null or p_to not in ('submitted', 'under_review', 'needs_info', 'finalist', 'rejected', 'withdrawn') then
    raise exception 'invalid_status' using errcode = 'P0001';
  end if;

  select * into v_nom from public.nominations where id = p_nomination for update;
  if not found then
    raise exception 'nomination_not_found' using errcode = 'P0001';
  end if;
  v_from := v_nom.status;

  -- Who is acting?
  select role into v_role from public.profiles where id = p_actor and org_id = v_nom.org_id;
  if v_role in ('owner', 'committee') then
    v_actor_type := 'staff';
  elsif p_actor is not null and (
          p_actor = v_nom.nominated_by_participant_id
          or p_actor = (select participant_id from public.nominee_profiles where id = v_nom.nominee_profile_id)) then
    v_actor_type := 'participant';
  else
    raise exception 'forbidden' using errcode = 'P0001';
  end if;

  if v_actor_type = 'participant' then
    if p_to <> 'withdrawn' or v_from in ('withdrawn', 'rejected') then
      raise exception 'illegal_transition' using errcode = 'P0001';
    end if;
    v_note_set := false;
  else
    v_ok := case
      when p_to = v_from then v_from in ('submitted', 'under_review', 'needs_info', 'finalist')
      when v_from = 'submitted'    then p_to in ('under_review', 'needs_info', 'finalist', 'rejected')
      when v_from = 'under_review' then p_to in ('needs_info', 'finalist', 'rejected')
      when v_from = 'needs_info'   then p_to in ('under_review', 'withdrawn')
      when v_from = 'finalist'     then p_to = 'rejected'
      else false
    end;
    if not v_ok then
      raise exception 'illegal_transition' using errcode = 'P0001';
    end if;
    if v_from = 'finalist' and p_to = 'rejected' and v_role <> 'owner' then
      raise exception 'owner_only' using errcode = 'P0001';
    end if;
  end if;

  select coalesce(jsonb_object_agg(category_id, status), '{}'::jsonb) into v_before_cat
  from public.nomination_categories where nomination_id = p_nomination;

  -- Explicit per-category statuses (staff only).
  if v_actor_type = 'staff' and p_category_statuses is not null then
    if jsonb_typeof(p_category_statuses) <> 'object' then
      raise exception 'invalid_category_status' using errcode = 'P0001';
    end if;
    for v_kv in select key, value #>> '{}' as val from jsonb_each(p_category_statuses) loop
      if v_kv.key !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
        raise exception 'invalid_category' using errcode = 'P0001';
      end if;
      if v_kv.val is null or v_kv.val not in ('pending', 'finalist', 'rejected') then
        raise exception 'invalid_category_status' using errcode = 'P0001';
      end if;
      update public.nomination_categories set status = v_kv.val
      where nomination_id = p_nomination and category_id = v_kv.key::uuid;
      if not found then
        raise exception 'invalid_category' using errcode = 'P0001';
      end if;
    end loop;
  end if;

  -- Derived category statuses.
  if p_to = 'finalist' then
    if not exists (select 1 from public.nomination_categories
                   where nomination_id = p_nomination and status = 'finalist') then
      update public.nomination_categories set status = 'finalist'
      where nomination_id = p_nomination and status = 'pending';
    end if;
    if not exists (select 1 from public.nomination_categories
                   where nomination_id = p_nomination and status = 'finalist') then
      raise exception 'no_finalist_category' using errcode = 'P0001';
    end if;
  elsif p_to = 'rejected' then
    update public.nomination_categories set status = 'rejected'
    where nomination_id = p_nomination and status <> 'rejected';
  end if;

  update public.nominations set
    status      = p_to,
    public_note = case when v_note_set then nullif(p_public_note, '') else public_note end,
    staff_notes = case
                    when v_actor_type = 'staff' and nullif(btrim(p_staff_note), '') is not null
                      then concat_ws(E'\n\n', staff_notes,
                                     '[' || to_char(now() at time zone 'utc', 'YYYY-MM-DD HH24:MI') || 'Z] ' || btrim(p_staff_note))
                    else staff_notes
                  end,
    reviewed_by = case when v_actor_type = 'staff' then p_actor else reviewed_by end,
    reviewed_at = case when v_actor_type = 'staff' then now() else reviewed_at end
  where id = p_nomination
  returning * into v_nom;

  if p_to <> v_from or v_note_set then
    insert into public.nomination_events (org_id, nomination_id, from_status, to_status, public_note, actor_type)
    values (v_nom.org_id, p_nomination, v_from, p_to,
            case when v_note_set then nullif(p_public_note, '') end, v_actor_type);
  end if;

  select coalesce(jsonb_object_agg(category_id, status), '{}'::jsonb) into v_after_cat
  from public.nomination_categories where nomination_id = p_nomination;

  perform public.write_audit(
    v_nom.org_id, v_actor_type, p_actor,
    case when p_to = v_from then 'nomination.updated' else 'nomination.' || p_to end,
    'nominations', p_nomination,
    jsonb_build_object('status', v_from, 'categories', v_before_cat),
    jsonb_build_object('status', p_to, 'categories', v_after_cat,
                       'public_note', case when v_note_set then p_public_note end,
                       'staff_note_added', v_actor_type = 'staff' and nullif(btrim(p_staff_note), '') is not null));

  return jsonb_build_object(
    'nomination_id',   p_nomination,
    'previous_status', v_from,
    'status',          v_nom.status,
    'public_note',     v_nom.public_note,
    'categories',      (select coalesce(jsonb_agg(jsonb_build_object('category_id', category_id, 'status', status)
                                                  order by category_id), '[]'::jsonb)
                        from public.nomination_categories where nomination_id = p_nomination),
    'updated_at',      v_nom.updated_at
  );
end;
$$;

-- ── resolve_status_token ────────────────────────────────────────────────────
-- Candidate-safe view of a nomination. Returns NULL for unknown / revoked /
-- expired tokens (never raises → no oracle beyond null vs. object).
create or replace function public.resolve_status_token(p_token_hash text)
returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_tok public.status_tokens%rowtype;
  v_out jsonb;
begin
  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    return null;
  end if;

  select * into v_tok from public.status_tokens
  where token_hash = p_token_hash
    and revoked_at is null
    and (expires_at is null or expires_at > now());
  if not found then
    return null;
  end if;

  update public.status_tokens set last_used_at = now() where id = v_tok.id;

  select jsonb_build_object(
    'nomination_id',  n.id,
    'org_id',         n.org_id,
    'participant_id', n.nominated_by_participant_id,   -- server-side use (withdraw); do not render
    'status',         n.status,
    'public_note',    n.public_note,
    'submitted_at',   n.submitted_at,
    'updated_at',     n.updated_at,
    'work_images',    to_jsonb(n.work_images),
    'season', jsonb_build_object(
      'id', s.id, 'year', s.year, 'name', s.name, 'slug', s.slug, 'status', s.status,
      'nominations_close_at', s.nominations_close_at,
      'voting_open_at', s.voting_open_at, 'voting_close_at', s.voting_close_at,
      'ceremony_at', s.ceremony_at),
    'profile', jsonb_build_object(
      'id', p.id, 'display_name', p.display_name, 'slug', p.slug, 'discipline', p.discipline,
      'bio', p.bio, 'pronouns', p.pronouns, 'city', p.city, 'photo_path', p.photo_path,
      'links', p.links, 'consent_public', p.consent_public),
    'categories', (
      select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'slug', c.slug, 'status', nc.status)
                                order by c.sort_order, c.name), '[]'::jsonb)
      from public.nomination_categories nc
      join public.award_categories c on c.id = nc.category_id
      where nc.nomination_id = n.id),
    'timeline', (
      select coalesce(jsonb_agg(jsonb_build_object('status', e.to_status, 'public_note', e.public_note, 'at', e.created_at)
                                order by e.created_at, e.id), '[]'::jsonb)
      from public.nomination_events e
      where e.nomination_id = n.id)
  ) into v_out
  from public.nominations n
  join public.seasons s          on s.id = n.season_id
  join public.nominee_profiles p on p.id = n.nominee_profile_id
  where n.id = v_tok.nomination_id;

  return v_out;
end;
$$;

-- ── mint_status_token ('resend my link') ────────────────────────────────────
create or replace function public.mint_status_token(p_nomination uuid, p_token_hash text)
returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_org     uuid;
  v_revoked int;
  v_id      uuid;
begin
  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'invalid_token_hash' using errcode = 'P0001';
  end if;

  select org_id into v_org from public.nominations where id = p_nomination for update;
  if not found then
    raise exception 'nomination_not_found' using errcode = 'P0001';
  end if;

  update public.status_tokens set revoked_at = now()
  where nomination_id = p_nomination and revoked_at is null;
  get diagnostics v_revoked = row_count;

  insert into public.status_tokens (org_id, nomination_id, token_hash)
  values (v_org, p_nomination, p_token_hash)
  returning id into v_id;

  perform public.write_audit(v_org, 'system', null, 'status_token.minted', 'nominations', p_nomination,
                             null, jsonb_build_object('revoked', v_revoked));

  return jsonb_build_object('token_id', v_id, 'nomination_id', p_nomination, 'revoked_count', v_revoked);
end;
$$;

-- ── RPC grants: service_role only ───────────────────────────────────────────
revoke all on function public.upsert_participant(uuid, text, text, text, text, text, text, text, boolean, boolean)
  from public, anon, authenticated;
revoke all on function public.submit_nomination(uuid, uuid, uuid, jsonb, uuid[], text[], text)
  from public, anon, authenticated;
revoke all on function public.transition_nomination(uuid, text, uuid, text, text, jsonb)
  from public, anon, authenticated;
revoke all on function public.resolve_status_token(text) from public, anon, authenticated;
revoke all on function public.mint_status_token(uuid, text) from public, anon, authenticated;

grant execute on function public.upsert_participant(uuid, text, text, text, text, text, text, text, boolean, boolean) to service_role;
grant execute on function public.submit_nomination(uuid, uuid, uuid, jsonb, uuid[], text[], text) to service_role;
grant execute on function public.transition_nomination(uuid, text, uuid, text, text, jsonb) to service_role;
grant execute on function public.resolve_status_token(text) to service_role;
grant execute on function public.mint_status_token(uuid, text) to service_role;
