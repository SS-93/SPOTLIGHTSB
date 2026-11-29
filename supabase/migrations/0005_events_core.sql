-- Denver Spotlight — Phase 3 Migration 0005
-- Event series and events tables.
-- Depends on: 0003_orgs_and_profiles.sql, 0004_media.sql
-- Idempotent. Never edit after applying — add a new migration.
-- Applied: (pending)

-- ── event_series ─────────────────────────────────────────────────────────────
-- Groups events into named series (e.g. Spotlight Connects, Denver Spotlight Awards).
create table if not exists event_series (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references organizations(id),
  slug        text not null,
  name        text not null,
  kind        text not null check (kind in ('awards', 'connects')),
  description text,
  unique (org_id, slug)
);

alter table event_series enable row level security;

do $$ begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'event_series' and policyname = 'event_series_org_read'
  ) then
    create policy event_series_org_read on event_series
      for select to authenticated
      using (org_id = public.current_org_id());
  end if;
end $$;

do $$ begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'event_series' and policyname = 'event_series_org_write'
  ) then
    create policy event_series_org_write on event_series
      for all to authenticated
      using (
        org_id = public.current_org_id()
        and public.current_role_name() in ('owner', 'editor')
      )
      with check (
        org_id = public.current_org_id()
        and public.current_role_name() in ('owner', 'editor')
      );
  end if;
end $$;

-- ── events ───────────────────────────────────────────────────────────────────
-- Individual event instances. Public reads go through the service role
-- server-side (always filtered to status = 'published'). Anon key has no
-- policy — drafts must never reach a browser.
create table if not exists events (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references organizations(id),
  series_id     uuid references event_series(id),
  title         text not null,
  slug          text not null,
  starts_at     timestamptz,
  ends_at       timestamptz,
  venue_name    text,
  venue_address text,
  status        text not null default 'draft'
                  check (status in ('draft', 'published', 'past')),
  rsvp_enabled  boolean not null default false,
  hero_media_id uuid references media_assets(id),
  body          text,
  created_at    timestamptz not null default now(),
  unique (org_id, slug)
);

alter table events enable row level security;

-- Authenticated editors/owners can read all events in their org (incl. drafts).
do $$ begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'events' and policyname = 'events_auth_read'
  ) then
    create policy events_auth_read on events
      for select to authenticated
      using (org_id = public.current_org_id());
  end if;
end $$;

do $$ begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'events' and policyname = 'events_auth_write'
  ) then
    create policy events_auth_write on events
      for all to authenticated
      using (
        org_id = public.current_org_id()
        and public.current_role_name() in ('owner', 'editor')
      )
      with check (
        org_id = public.current_org_id()
        and public.current_role_name() in ('owner', 'editor')
      );
  end if;
end $$;

-- NOTE: No anon policy. Public site reads use service_role server-side
-- with an explicit `status = 'published'` filter. Never expose drafts to anon.

-- ── Indexes ───────────────────────────────────────────────────────────────────
create index if not exists events_org_starts_at_idx on events (org_id, starts_at desc);
create index if not exists events_org_status_idx on events (org_id, status);
create index if not exists events_series_id_idx on events (series_id);
create index if not exists events_hero_media_id_idx on events (hero_media_id);
create index if not exists event_series_org_id_idx on event_series (org_id);
