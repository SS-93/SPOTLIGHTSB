-- Denver Spotlight — Migration 0011
-- Awards voting: finalists, ballots, append-only votes, cast_ballot() RPC,
-- staff-only tallies view, anon-safe finalists view.
-- Also widens verification_codes.purpose with 'staff_reset' (Backstage
-- password reset codes, sent by the app via Resend).
-- Depends on: 0003 (profiles/helpers), 0007 (write_audit), 0008 (seasons,
--             award_categories, participants, nominee_profiles, verification_codes)
-- Idempotent: safe to re-run.
-- Applied: LOCAL ONLY (written 2026-11-28). Not on the live project yet.
--
-- ACCESS MODEL
--   anon          : NO table access. Only the view public_finalists
--                   (seasons in status 'voting', active finalists only).
--   staff (JWT)   : award_finalists: owner/committee/editor read, owner/committee write.
--                   award_ballots / award_votes: owner/committee READ only.
--                   award_tallies view: owner/committee only (editors get 0 rows).
--   service_role  : the Next.js server. Casts ballots ONLY via cast_ballot()
--                   after it has verified the voter's email code.
--
-- RULE: 1 pick per category per participant (= verified email) per season.
--   Enforced by award_votes_one_per_category (participant_id, category_id, season_id).
--   A voter may come back later and vote in categories they skipped.
--
-- APPEND-ONLY: award_ballots and award_votes reject UPDATE / DELETE / TRUNCATE
--   for every role. To discount a fraudulent voter, add 'blocked' to
--   participants.flags — award_tallies.valid_votes excludes them.

-- ── award_categories: composite key so children can pin (id, season, org) ──
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'award_categories_id_season_org_key') then
    alter table public.award_categories
      add constraint award_categories_id_season_org_key unique (id, season_id, org_id);
  end if;
end $$;

-- ── verification_codes.purpose += staff_reset ──────────────────────────────
alter table public.verification_codes drop constraint if exists verification_codes_purpose_check;
alter table public.verification_codes add constraint verification_codes_purpose_check
  check (purpose in ('nominate', 'vote', 'lobby', 'staff_reset'));

-- ── award_finalists ─────────────────────────────────────────────────────────
-- Who can be voted for in a category. Usually promoted from a finalist
-- nomination (nominee_profile_id set) but may be entered by staff directly.
create table if not exists public.award_finalists (
  id                 uuid primary key default gen_random_uuid(),
  org_id             uuid not null,
  season_id          uuid not null,
  category_id        uuid not null,
  nominee_profile_id uuid references public.nominee_profiles(id) on delete set null,
  display_name       text not null check (length(btrim(display_name)) between 1 and 120),
  subtitle           text check (subtitle is null or length(subtitle) <= 160),
  photo_url          text check (photo_url is null or photo_url ~* '^(https?://|/)[^\s]+$'),
  sort_order         int  not null default 0,
  is_active          boolean not null default true,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  constraint award_finalists_pick_key unique (id, category_id, season_id, org_id),
  constraint award_finalists_category_fkey foreign key (category_id, season_id, org_id)
    references public.award_categories (id, season_id, org_id) on delete cascade
);

create unique index if not exists award_finalists_category_name_key
  on public.award_finalists (category_id, lower(display_name));
create index if not exists award_finalists_season_idx on public.award_finalists (season_id, category_id, sort_order);
create index if not exists award_finalists_org_idx on public.award_finalists (org_id);
create index if not exists award_finalists_profile_idx on public.award_finalists (nominee_profile_id);

-- ── award_ballots (one row per submission; groups its picks) ───────────────
create table if not exists public.award_ballots (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null,
  season_id      uuid not null,
  participant_id uuid not null,
  pick_count     int  not null check (pick_count > 0),
  ip_hash        text,
  created_at     timestamptz not null default now(),
  constraint award_ballots_id_org_key unique (id, season_id, participant_id, org_id),
  constraint award_ballots_season_fkey foreign key (season_id, org_id)
    references public.seasons (id, org_id),
  constraint award_ballots_participant_fkey foreign key (participant_id, org_id)
    references public.participants (id, org_id)
);

create index if not exists award_ballots_season_created_idx on public.award_ballots (season_id, created_at desc);
create index if not exists award_ballots_participant_idx on public.award_ballots (participant_id);
create index if not exists award_ballots_ip_idx on public.award_ballots (season_id, ip_hash);
create index if not exists award_ballots_org_idx on public.award_ballots (org_id);

-- ── award_votes (append-only) ───────────────────────────────────────────────
create table if not exists public.award_votes (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null,
  season_id      uuid not null,
  category_id    uuid not null,
  finalist_id    uuid not null,
  participant_id uuid not null,
  ballot_id      uuid not null,
  created_at     timestamptz not null default now(),
  constraint award_votes_one_per_category unique (participant_id, category_id, season_id),
  constraint award_votes_finalist_fkey foreign key (finalist_id, category_id, season_id, org_id)
    references public.award_finalists (id, category_id, season_id, org_id),
  constraint award_votes_ballot_fkey foreign key (ballot_id, season_id, participant_id, org_id)
    references public.award_ballots (id, season_id, participant_id, org_id)
);

create index if not exists award_votes_season_category_idx on public.award_votes (season_id, category_id, finalist_id);
create index if not exists award_votes_finalist_idx on public.award_votes (finalist_id);
create index if not exists award_votes_ballot_idx on public.award_votes (ballot_id);
create index if not exists award_votes_created_idx on public.award_votes (season_id, created_at desc);
create index if not exists award_votes_org_idx on public.award_votes (org_id);

-- ── Triggers ────────────────────────────────────────────────────────────────
drop trigger if exists award_finalists_set_updated_at on public.award_finalists;
create trigger award_finalists_set_updated_at
  before update on public.award_finalists
  for each row execute function public.set_updated_at();

create or replace function public.award_votes_block_mutation()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  raise exception 'append_only' using errcode = '42501';
end;
$$;

revoke all on function public.award_votes_block_mutation() from public, anon, authenticated;

drop trigger if exists award_votes_no_update_delete on public.award_votes;
create trigger award_votes_no_update_delete
  before update or delete on public.award_votes
  for each row execute function public.award_votes_block_mutation();
drop trigger if exists award_votes_no_truncate on public.award_votes;
create trigger award_votes_no_truncate
  before truncate on public.award_votes
  for each statement execute function public.award_votes_block_mutation();

drop trigger if exists award_ballots_no_update_delete on public.award_ballots;
create trigger award_ballots_no_update_delete
  before update or delete on public.award_ballots
  for each row execute function public.award_votes_block_mutation();
drop trigger if exists award_ballots_no_truncate on public.award_ballots;
create trigger award_ballots_no_truncate
  before truncate on public.award_ballots
  for each statement execute function public.award_votes_block_mutation();

-- ── RLS ─────────────────────────────────────────────────────────────────────
alter table public.award_finalists enable row level security;
alter table public.award_ballots   enable row level security;
alter table public.award_votes     enable row level security;

drop policy if exists award_finalists_staff_read on public.award_finalists;
create policy award_finalists_staff_read on public.award_finalists
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee', 'editor'));

drop policy if exists award_finalists_staff_write on public.award_finalists;
create policy award_finalists_staff_write on public.award_finalists
  for all to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'))
  with check (org_id = (select public.current_org_id())
              and (select public.current_role_name()) in ('owner', 'committee'));

drop policy if exists award_ballots_staff_read on public.award_ballots;
create policy award_ballots_staff_read on public.award_ballots
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'));

drop policy if exists award_votes_staff_read on public.award_votes;
create policy award_votes_staff_read on public.award_votes
  for select to authenticated
  using (org_id = (select public.current_org_id())
         and (select public.current_role_name()) in ('owner', 'committee'));

-- ── Grants ──────────────────────────────────────────────────────────────────
revoke all on public.award_finalists, public.award_ballots, public.award_votes from anon;
revoke all on public.award_ballots, public.award_votes from authenticated;
grant select on public.award_ballots, public.award_votes to authenticated;
grant select, insert, update, delete on public.award_finalists to authenticated;
revoke update, delete, truncate on public.award_ballots, public.award_votes from service_role;
grant select, insert on public.award_ballots, public.award_votes to service_role;
grant select, insert, update, delete on public.award_finalists to service_role;

-- ── public_finalists (anon-safe; voting seasons only) ──────────────────────
-- security_invoker = false is DELIBERATE (same pattern as public_categories).
create or replace view public.public_finalists
with (security_invoker = false)
as
select f.id, f.org_id, o.slug as org_slug,
       f.season_id, s.slug as season_slug,
       f.category_id, c.slug as category_slug, c.name as category_name,
       c.description as category_description, c.sort_order as category_sort_order,
       f.display_name, f.subtitle, f.photo_url, f.sort_order
from public.award_finalists f
join public.award_categories c on c.id = f.category_id
join public.seasons s          on s.id = f.season_id
join public.organizations o    on o.id = f.org_id
where s.status = 'voting' and f.is_active and c.is_open;

revoke all on public.public_finalists from public;
grant select on public.public_finalists to anon, authenticated, service_role;

-- ── award_tallies (staff only) ──────────────────────────────────────────────
-- security_invoker = true: the caller's RLS applies to every underlying table.
-- The role filter makes editors see no rows instead of misleading zeros.
create or replace view public.award_tallies
with (security_invoker = true)
as
select f.org_id, f.season_id,
       c.id as category_id, c.name as category_name, c.sort_order as category_sort_order,
       f.id as finalist_id, f.display_name, f.subtitle, f.is_active,
       count(v.id)::int as votes,
       (count(v.id) filter (where not ('blocked' = any(coalesce(p.flags, '{}')))))::int as valid_votes
from public.award_finalists f
join public.award_categories c on c.id = f.category_id
left join public.award_votes v  on v.finalist_id = f.id
left join public.participants p on p.id = v.participant_id
where public.is_privileged_caller()
   or (select public.current_role_name()) in ('owner', 'committee')
group by f.org_id, f.season_id, c.id, c.name, c.sort_order, f.id, f.display_name, f.subtitle, f.is_active;

revoke all on public.award_tallies from public, anon;
grant select on public.award_tallies to authenticated, service_role;

-- ═══════════════════════════════════════════════════════════════════════════
-- cast_ballot — SECURITY INVOKER, service_role only.
-- p_picks: [{"category_id": uuid, "finalist_id": uuid}, ...]  (1..50 items)
-- Errors (P0001): season_not_found | voting_closed | participant_not_found |
--   participant_unverified | participant_blocked | invalid_pick | already_voted
-- All-or-nothing: if ANY pick is in a category already voted, nothing is saved.
-- ═══════════════════════════════════════════════════════════════════════════
create or replace function public.cast_ballot(
  p_participant uuid,
  p_season      uuid,
  p_picks       jsonb,
  p_ip_hash     text default null
) returns jsonb
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_season    public.seasons%rowtype;
  v_part      public.participants%rowtype;
  v_ballot_id uuid;
  v_cats      uuid[];
  v_fins      uuid[];
  v_count     int;
  v_distinct  int;
  v_valid     int;
  v_out       jsonb;
begin
  select * into v_season from public.seasons where id = p_season for share;
  if not found then
    raise exception 'season_not_found' using errcode = 'P0001';
  end if;
  if v_season.status <> 'voting'
     or (v_season.voting_open_at  is not null and now() <  v_season.voting_open_at)
     or (v_season.voting_close_at is not null and now() >= v_season.voting_close_at) then
    raise exception 'voting_closed' using errcode = 'P0001';
  end if;

  select * into v_part from public.participants
  where id = p_participant and org_id = v_season.org_id
  for update;  -- serialises concurrent ballots from the same voter
  if not found then
    raise exception 'participant_not_found' using errcode = 'P0001';
  end if;
  if v_part.email_verified_at is null then
    raise exception 'participant_unverified' using errcode = 'P0001';
  end if;
  if 'blocked' = any(v_part.flags) then
    raise exception 'participant_blocked' using errcode = 'P0001';
  end if;

  -- Shape: non-empty array of {category_id, finalist_id} with uuid strings.
  if p_picks is null or jsonb_typeof(p_picks) <> 'array'
     or jsonb_array_length(p_picks) = 0 or jsonb_array_length(p_picks) > 50
     or exists (
       select 1 from jsonb_array_elements(p_picks) e
       where jsonb_typeof(e) <> 'object'
          or coalesce(e->>'category_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          or coalesce(e->>'finalist_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     ) then
    raise exception 'invalid_pick' using errcode = 'P0001';
  end if;

  select array_agg((e->>'category_id')::uuid order by o), array_agg((e->>'finalist_id')::uuid order by o)
    into v_cats, v_fins
  from jsonb_array_elements(p_picks) with ordinality as t(e, o);

  v_count := cardinality(v_cats);
  select count(distinct c) into v_distinct from unnest(v_cats) as c;
  if v_count <> v_distinct then
    raise exception 'invalid_pick' using errcode = 'P0001';  -- two picks in one category
  end if;

  -- Every pick: active finalist, in that category, in this season, category open.
  select count(*) into v_valid
  from unnest(v_cats, v_fins) as k(category_id, finalist_id)
  join public.award_finalists f
    on f.id = k.finalist_id and f.category_id = k.category_id
   and f.season_id = p_season and f.org_id = v_season.org_id and f.is_active
  join public.award_categories c on c.id = f.category_id and c.is_open;
  if v_valid <> v_count then
    raise exception 'invalid_pick' using errcode = 'P0001';
  end if;

  if exists (
    select 1 from public.award_votes v
    where v.participant_id = p_participant and v.season_id = p_season
      and v.category_id = any(v_cats)
  ) then
    raise exception 'already_voted' using errcode = 'P0001';
  end if;

  begin
    insert into public.award_ballots (org_id, season_id, participant_id, pick_count, ip_hash)
    values (v_season.org_id, p_season, p_participant, v_count, p_ip_hash)
    returning id into v_ballot_id;

    insert into public.award_votes (org_id, season_id, category_id, finalist_id, participant_id, ballot_id)
    select v_season.org_id, p_season, k.category_id, k.finalist_id, p_participant, v_ballot_id
    from unnest(v_cats, v_fins) as k(category_id, finalist_id);
  exception when unique_violation then
    raise exception 'already_voted' using errcode = 'P0001';
  end;

  update public.participants set last_ip_hash = coalesce(p_ip_hash, last_ip_hash) where id = p_participant;

  select jsonb_build_object(
    'ballot_id',  v_ballot_id,
    'season_id',  p_season,
    'created_at', now(),
    'picks', coalesce(jsonb_agg(jsonb_build_object(
               'category_id', c.id, 'category_name', c.name,
               'finalist_id', f.id, 'finalist_name', f.display_name)
             order by c.sort_order, c.name), '[]'::jsonb)
  ) into v_out
  from unnest(v_cats, v_fins) as k(category_id, finalist_id)
  join public.award_categories c on c.id = k.category_id
  join public.award_finalists f  on f.id = k.finalist_id;

  perform public.write_audit(
    v_season.org_id, 'participant', p_participant, 'ballot_cast', 'award_ballots', v_ballot_id, null,
    jsonb_build_object('season_id', p_season, 'pick_count', v_count, 'picks', v_out->'picks'),
    p_ip_hash);

  return v_out;
end;
$$;

revoke all on function public.cast_ballot(uuid, uuid, jsonb, text) from public, anon, authenticated;
grant execute on function public.cast_ballot(uuid, uuid, jsonb, text) to service_role;
