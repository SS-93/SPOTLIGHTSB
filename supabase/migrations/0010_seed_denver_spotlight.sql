-- Denver Spotlight — Phase 3 Migration 0010
-- Seed data: org row, event series, 4 Spotlight Connects 2026 events,
-- Sep 17 ballot (status=draft), and placeholder performer slots.
-- Depends on: 0003, 0004, 0005, 0006
-- Idempotent via ON CONFLICT DO NOTHING / DO UPDATE.
-- Applied: (pending)

-- ── 1. Denver Spotlight org row ───────────────────────────────────────────────
insert into organizations (id, slug, name)
values (
  'a1b2c3d4-0001-0001-0001-000000000001',
  'denver-spotlight',
  'Denver Spotlight'
)
on conflict (slug) do nothing;

-- ── 2. Event series ───────────────────────────────────────────────────────────
-- Spotlight Connects — the 4-part summer series (2026)
insert into event_series (id, org_id, slug, name, kind, description)
values (
  'a1b2c3d4-0002-0001-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'spotlight-connects',
  'Spotlight Connects',
  'connects',
  'A monthly networking and open mic series bringing together musicians, comedians, photographers, artists, entrepreneurs, and community members.'
)
on conflict (org_id, slug) do nothing;

-- Denver Spotlight Awards — annual awards show
insert into event_series (id, org_id, slug, name, kind, description)
values (
  'a1b2c3d4-0002-0002-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'denver-spotlight-awards',
  'Denver Spotlight Awards',
  'awards',
  'An annual awards show recognizing the people, businesses, artists, and creatives making an impact throughout the Denver community.'
)
on conflict (org_id, slug) do nothing;

-- ── 3. Spotlight Connects 2026 events ─────────────────────────────────────────
-- All 7–10pm MDT (UTC-6 in September = UTC+0 would be 01:00–04:00 next day)
-- MDT = UTC-6

-- Event 1: Jun 18 — Club Vinyl Rooftop (PAST)
insert into events (id, org_id, series_id, title, slug, starts_at, ends_at, venue_name, venue_address, status)
values (
  'a1b2c3d4-0003-0001-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0002-0001-0001-000000000001',
  'Spotlight Connects — Summer Kickoff',
  'spotlight-connects-jun-2026',
  '2026-06-18 19:00:00-06',
  '2026-06-18 22:00:00-06',
  'Club Vinyl Rooftop',
  'Denver, CO',
  'past'
)
on conflict (org_id, slug) do nothing;

-- Event 2: Jul 16 — Beacon (PAST)
insert into events (id, org_id, series_id, title, slug, starts_at, ends_at, venue_name, venue_address, status)
values (
  'a1b2c3d4-0003-0002-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0002-0001-0001-000000000001',
  'Spotlight Connects — July',
  'spotlight-connects-jul-2026',
  '2026-07-16 19:00:00-06',
  '2026-07-16 22:00:00-06',
  'Beacon',
  'Denver, CO',
  'past'
)
on conflict (org_id, slug) do nothing;

-- Event 3: Aug 20 — Improper City (PAST)
insert into events (id, org_id, series_id, title, slug, starts_at, ends_at, venue_name, venue_address, status)
values (
  'a1b2c3d4-0003-0003-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0002-0001-0001-000000000001',
  'Spotlight Connects — August',
  'spotlight-connects-aug-2026',
  '2026-08-20 19:00:00-06',
  '2026-08-20 22:00:00-06',
  'Improper City',
  'Denver, CO',
  'past'
)
on conflict (org_id, slug) do nothing;

-- Event 4: Sep 17 — Number 38 (PUBLISHED — THE LIVE EVENT)
insert into events (id, org_id, series_id, title, slug, starts_at, ends_at, venue_name, venue_address, status, rsvp_enabled)
values (
  'a1b2c3d4-0003-0004-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0002-0001-0001-000000000001',
  'Spotlight Connects — Season Finale',
  'spotlight-connects-sep-2026',
  '2026-09-17 19:00:00-06',
  '2026-09-17 22:00:00-06',
  'Number 38',
  '3560 Chestnut Pl, Denver, CO 80216',
  'published',
  true
)
on conflict (org_id, slug) do update set
  status = 'published',
  rsvp_enabled = true;

-- ── 4. Sep 17 ballot (status=draft until event night) ─────────────────────────
-- opens_at / closes_at = 7pm–10pm MDT Sep 17.
-- Access code: 0006 stores only access_code_hash (sha256 hex), set by the app
-- before the event. The original plaintext access_code column was dropped in 0006,
-- so it is no longer seeded here (fixed 2026-11-28; this broke fresh resets).
insert into ballots (id, org_id, event_id, title, opens_at, closes_at, status)
values (
  'a1b2c3d4-0004-0001-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0003-0004-0001-000000000001',
  'Favorite Performer — Sep 17 Spotlight Connects',
  '2026-09-17 19:00:00-06',
  '2026-09-17 22:00:00-06',
  'draft'                   -- flip to 'open' on the night; set access_code_hash first
)
on conflict (id) do update set
  status = excluded.status;

-- ── 5. Performer placeholders for Sep 17 ─────────────────────────────────────
-- The actual performers (BAE Wave, GABRL, LIAM DEVER, 3 HEADLINERS etc.)
-- need to be filled in by the team. These are placeholder slugs.
-- Update name/bio/discipline via SQL or the admin UI before the event.
-- Set status = 'published' when each performer's info is ready.

-- Performer 1
insert into performers (id, org_id, event_id, name, slug, discipline, status, sort_order)
values (
  'a1b2c3d4-0005-0001-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0003-0004-0001-000000000001',
  'Performer 1 — TBD',
  'performer-1',
  'musician',
  'draft',
  1
)
on conflict (org_id, event_id, slug) do nothing;

-- Performer 2
insert into performers (id, org_id, event_id, name, slug, discipline, status, sort_order)
values (
  'a1b2c3d4-0005-0002-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0003-0004-0001-000000000001',
  'Performer 2 — TBD',
  'performer-2',
  'musician',
  'draft',
  2
)
on conflict (org_id, event_id, slug) do nothing;

-- Performer 3
insert into performers (id, org_id, event_id, name, slug, discipline, status, sort_order)
values (
  'a1b2c3d4-0005-0003-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0003-0004-0001-000000000001',
  'Performer 3 — TBD',
  'performer-3',
  'musician',
  'draft',
  3
)
on conflict (org_id, event_id, slug) do nothing;

-- Performer 4
insert into performers (id, org_id, event_id, name, slug, discipline, status, sort_order)
values (
  'a1b2c3d4-0005-0004-0001-000000000001',
  'a1b2c3d4-0001-0001-0001-000000000001',
  'a1b2c3d4-0003-0004-0001-000000000001',
  'Performer 4 — TBD',
  'performer-4',
  'musician',
  'draft',
  4
)
on conflict (org_id, event_id, slug) do nothing;

-- ── 6. Wire performers into ballot entries ─────────────────────────────────────
-- Each ballot_entry links a performer to the Sep 17 ballot.
-- Sort order matches performers.
insert into ballot_entries (id, ballot_id, performer_id, sort_order)
values
  ('a1b2c3d4-0006-0001-0001-000000000001', 'a1b2c3d4-0004-0001-0001-000000000001', 'a1b2c3d4-0005-0001-0001-000000000001', 1),
  ('a1b2c3d4-0006-0002-0001-000000000001', 'a1b2c3d4-0004-0001-0001-000000000001', 'a1b2c3d4-0005-0002-0001-000000000001', 2),
  ('a1b2c3d4-0006-0003-0001-000000000001', 'a1b2c3d4-0004-0001-0001-000000000001', 'a1b2c3d4-0005-0003-0001-000000000001', 3),
  ('a1b2c3d4-0006-0004-0001-000000000001', 'a1b2c3d4-0004-0001-0001-000000000001', 'a1b2c3d4-0005-0004-0001-000000000001', 4)
on conflict (ballot_id, performer_id) do nothing;

-- ── Done ──────────────────────────────────────────────────────────────────────
-- To update before event night:
--   UPDATE performers SET name='BAE Wave', discipline='musician', bio='...', status='published'
--     WHERE id = 'a1b2c3d4-0005-0001-0001-000000000001';
--   UPDATE ballots SET status='open', access_code_hash=encode(sha256('<code>'::bytea), 'hex')
--     WHERE id = 'a1b2c3d4-0004-0001-0001-000000000001';
