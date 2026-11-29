-- Denver Spotlight — Migration 0006
-- Performers, ballots, ballot entries, votes, and the STAFF-ONLY tally view.
-- Depends on: 0003, 0004, 0005
-- Idempotent: safe to re-run.
-- Applied: NOT APPLIED (written 2026-09-02 for the Sep 17 Connects vote, which
-- never shipped; security-hardened 2026-11-15 — S3, S4).
--
-- S3 FIX: `ballot_tallies` was granted to anon with security_invoker = false,
--   leaking draft performers and live counts. It is now security_invoker = true,
--   not granted to anon, and only returns rows to owner/committee of the org.
--   Public results arrive in Phase 4 as a separate `results_public` view
--   (published + closed only).
-- S4 FIX: votes.entry_id could point at an entry from a DIFFERENT ballot. Now a
--   composite FK (ballot_id, entry_id) → ballot_entries (ballot_id, id).
-- ACCESS CODE: ballots.access_code (plaintext) is replaced by access_code_hash
--   (lower hex sha256 of the upper-cased, trimmed code). The awards model
--   (Phase 4) uses verified participants instead, so it is optional and only
--   kept for possible in-venue Connects ballots. Never store the plaintext.
--
-- Roles (L10): ballots/entries/votes = integrity domain → owner/committee.
-- Performers are display content → owner/editor write, all staff read.

-- ── performers ──────────────────────────────────────────────────────────────
create table if not exists public.performers (
  id             uuid primary key default gen_random_uuid(),
  org_id         uuid not null references public.organizations(id),
  event_id       uuid not null references public.events(id) on delete cascade,
  name           text not null,
  slug           text not null,
  discipline     text,           -- musician | comedian | poet | dj | artist | other
  bio            text,
  photo_media_id uuid references public.media_assets(id) on delete set null,
  links          jsonb,          -- [{label: "Spotify", url: "https://..."}]
  sort_order     int not null default 0,
  status         text not null default 'draft'
                   check (status in ('draft', 'published')),
  created_at     timestamptz not null default now(),
  unique (org_id, event_id, slug)
);

alter table public.performers enable row level security;

drop policy if exists performers_auth_read on public.performers;
create policy performers_auth_read on public.performers
  for select to authenticated
  using (org_id = (select public.current_org_id()));

drop policy if exists performers_auth_write on public.performers;
create policy performers_auth_write on public.performers
  for all to authenticated
  using (org_id = (select public.current_org_id()) and (select public.current_role_name()) in ('owner', 'editor'))
  with check (org_id = (select public.current_org_id()) and (select public.current_role_name()) in ('owner', 'editor'));

-- ── ballots ─────────────────────────────────────────────────────────────────
create table if not exists public.ballots (
  id               uuid primary key default gen_random_uuid(),
  org_id           uuid not null references public.organizations(id),
  event_id         uuid not null references public.events(id) on delete cascade,
  title            text not null,
  opens_at         timestamptz,
  closes_at        timestamptz,
  status           text not null default 'draft'
                     check (status in ('draft', 'open', 'closed')),
  access_code_hash text check (access_code_hash is null or access_code_hash ~ '^[0-9a-f]{64}$'),
  created_at       timestamptz not null default now()
);

-- Converge older drafts: drop the plaintext column if it ever existed.
alter table public.ballots add column if not exists access_code_hash text;
alter table public.ballots drop column if exists access_code;

alter table public.ballots enable row level security;

drop policy if exists ballots_auth_read on public.ballots;
create policy ballots_auth_read on public.ballots
  for select to authenticated
  using (org_id = (select public.current_org_id()));

drop policy if exists ballots_auth_write on public.ballots;
create policy ballots_auth_write on public.ballots
  for all to authenticated
  using (org_id = (select public.current_org_id()) and (select public.current_role_name()) in ('owner', 'committee'))
  with check (org_id = (select public.current_org_id()) and (select public.current_role_name()) in ('owner', 'committee'));

-- ── ballot_entries ──────────────────────────────────────────────────────────
create table if not exists public.ballot_entries (
  id           uuid primary key default gen_random_uuid(),
  ballot_id    uuid not null references public.ballots(id) on delete cascade,
  performer_id uuid not null references public.performers(id) on delete cascade,
  sort_order   int not null default 0,
  unique (ballot_id, performer_id),
  constraint ballot_entries_ballot_id_id_key unique (ballot_id, id)   -- S4 FK target
);

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'ballot_entries_ballot_id_id_key') then
    alter table public.ballot_entries
      add constraint ballot_entries_ballot_id_id_key unique (ballot_id, id);
  end if;
end $$;

alter table public.ballot_entries enable row level security;

drop policy if exists ballot_entries_auth_read on public.ballot_entries;
create policy ballot_entries_auth_read on public.ballot_entries
  for select to authenticated
  using (ballot_id in (select id from public.ballots where org_id = (select public.current_org_id())));

drop policy if exists ballot_entries_auth_write on public.ballot_entries;
create policy ballot_entries_auth_write on public.ballot_entries
  for all to authenticated
  using (
    ballot_id in (select id from public.ballots where org_id = (select public.current_org_id()))
    and (select public.current_role_name()) in ('owner', 'committee')
  )
  with check (
    ballot_id in (select id from public.ballots where org_id = (select public.current_org_id()))
    and (select public.current_role_name()) in ('owner', 'committee')
  );

-- ── votes ───────────────────────────────────────────────────────────────────
-- Append-only. ONE ROW PER VOTE. No anon/authenticated insert — the server
-- writes with the service role. ip_hash / ua_hash: salted HMAC, never raw.
create table if not exists public.votes (
  id           uuid primary key default gen_random_uuid(),
  ballot_id    uuid not null references public.ballots(id) on delete cascade,
  entry_id     uuid not null,
  voter_token  text not null,
  ip_hash      text,
  ua_hash      text,
  created_at   timestamptz not null default now(),
  unique (ballot_id, voter_token),
  constraint votes_entry_same_ballot_fkey
    foreign key (ballot_id, entry_id)
    references public.ballot_entries (ballot_id, id) on delete cascade
);

-- Converge older drafts: replace the single-column FK with the composite one.
alter table public.votes drop constraint if exists votes_entry_id_fkey;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'votes_entry_same_ballot_fkey') then
    alter table public.votes
      add constraint votes_entry_same_ballot_fkey
      foreign key (ballot_id, entry_id)
      references public.ballot_entries (ballot_id, id) on delete cascade;
  end if;
end $$;

alter table public.votes enable row level security;

drop policy if exists votes_auth_admin_read on public.votes;
create policy votes_auth_admin_read on public.votes
  for select to authenticated
  using (
    ballot_id in (select id from public.ballots where org_id = (select public.current_org_id()))
    and (select public.current_role_name()) in ('owner', 'committee')
  );

-- ── ballot_tallies VIEW (staff-only) ────────────────────────────────────────
-- security_invoker = true: the caller's RLS on votes/ballots/performers applies,
-- and the explicit role filter makes non-integrity staff see nothing rather
-- than misleading zero counts. NOT granted to anon.
drop view if exists public.ballot_tallies;
create view public.ballot_tallies
with (security_invoker = true)
as
select
  be.ballot_id,
  b.org_id,
  be.id           as entry_id,
  p.id            as performer_id,
  p.name          as performer_name,
  p.discipline,
  p.photo_media_id,
  p.links,
  be.sort_order,
  count(v.id)     as vote_count
from public.ballot_entries be
join public.ballots b    on b.id = be.ballot_id
join public.performers p on p.id = be.performer_id
left join public.votes v on v.ballot_id = be.ballot_id and v.entry_id = be.id
where b.org_id = (select public.current_org_id())
  and (select public.current_role_name()) in ('owner', 'committee')
group by be.ballot_id, b.org_id, be.id, p.id, p.name, p.discipline, p.photo_media_id, p.links, be.sort_order;

revoke all on public.ballot_tallies from public, anon;
grant select on public.ballot_tallies to authenticated, service_role;

-- ── Grants hygiene ──────────────────────────────────────────────────────────
revoke all on public.performers, public.ballots, public.ballot_entries, public.votes from anon;

-- ── Indexes ─────────────────────────────────────────────────────────────────
create index if not exists performers_org_event_idx on public.performers (org_id, event_id);
create index if not exists performers_event_status_idx on public.performers (event_id, status);
create index if not exists performers_photo_media_id_idx on public.performers (photo_media_id);
create index if not exists ballots_org_event_idx on public.ballots (org_id, event_id);
create index if not exists ballots_event_id_idx on public.ballots (event_id);
create index if not exists ballots_status_idx on public.ballots (status);
create index if not exists ballot_entries_ballot_id_idx on public.ballot_entries (ballot_id);
create index if not exists ballot_entries_performer_id_idx on public.ballot_entries (performer_id);
create index if not exists votes_ballot_entry_idx on public.votes (ballot_id, entry_id);
create index if not exists votes_entry_id_idx on public.votes (entry_id);
create index if not exists votes_created_at_idx on public.votes (created_at desc);
-- (ballot_id, voter_token) is already indexed by its UNIQUE constraint.
