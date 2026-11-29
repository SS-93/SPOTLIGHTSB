-- Denver Spotlight — LOCAL TEST SEED (supabase db reset only)
--
-- !! NEVER apply this file to the live project. !!
-- `supabase db reset` loads it after the migrations on the LOCAL stack.
-- `supabase db push` does NOT run it (unless --include-seed is passed — don't).
-- Everything here is fictional sample data for testing the voting flow.

-- Test season, open for voting, email verification only (no SMS yet).
insert into public.seasons (id, org_id, year, name, slug, status, voting_open_at, voting_close_at, rules)
values (
  'b0000000-0000-4000-8000-000000002027',
  'a1b2c3d4-0001-0001-0001-000000000001',
  2027,
  '4th Annual Denver Spotlight Awards (LOCAL TEST)',
  'test-2027',
  'voting',
  now() - interval '1 day',
  null,
  '{
    "votes_per_category": 1,
    "vote_frequency": "once",
    "allow_self_vote": true,
    "require_email": true,
    "require_sms": false,
    "max_categories_per_nomination": 3,
    "max_work_images": 3,
    "nominations_require_review": true
  }'::jsonb
)
on conflict (id) do nothing;

-- The 8 wireframe categories.
insert into public.award_categories (id, org_id, season_id, name, slug, description, sort_order)
select ('c0000000-0000-4000-8000-00000000000' || n)::uuid,
       'a1b2c3d4-0001-0001-0001-000000000001',
       'b0000000-0000-4000-8000-000000002027',
       name, slug, blurb, n
from (values
  (1, 'Artist of the Year',     'artist-of-the-year',    'A Denver artist whose work defined the year.'),
  (2, 'Best Live Performance',  'best-live-performance', 'One night on a Denver stage people still talk about.'),
  (3, 'Breakout Act',           'breakout-act',          'First full year of real momentum.'),
  (4, 'DJ of the Year',         'dj-of-the-year',        'Selector, producer or resident shaping the city''s dance floors.'),
  (5, 'Venue of the Year',      'venue-of-the-year',     'The room that showed up for local creatives.'),
  (6, 'Visual Artist',          'visual-artist',         'Painting, murals, photography, mixed media.'),
  (7, 'Creative Entrepreneur',  'creative-entrepreneur', 'A business built on and for Denver''s creative scene.'),
  (8, 'Community Champion',     'community-champion',    'Someone lifting others up, on or off stage.')
) as t(n, name, slug, blurb)
on conflict (id) do nothing;

-- Sample finalists (fictional).
insert into public.award_finalists (org_id, season_id, category_id, display_name, subtitle, sort_order)
select 'a1b2c3d4-0001-0001-0001-000000000001',
       'b0000000-0000-4000-8000-000000002027',
       ('c0000000-0000-4000-8000-00000000000' || cat)::uuid,
       name, sub, ord
from (values
  (1, 1, 'Marcus Delray',          'Soul / R&B · Denver'),
  (1, 2, 'Sofia Vega',             'Latin Indie · Aurora'),
  (1, 3, 'North Table Collective', 'Folk / Americana · Golden'),
  (1, 4, 'Amara Jones',            'Neo-Soul · Five Points'),
  (2, 1, 'The Low Hums',           'Live at the Bluebird'),
  (2, 2, 'Kai Monroe',             'Red Rocks opener'),
  (2, 3, 'Velvet Static',          'Larimer Lounge residency'),
  (3, 1, 'Lila Frost',             'Dream Pop · Denver'),
  (3, 2, 'Juniper Ash',            'Hip-Hop · Montbello'),
  (3, 3, 'Copper Lane',            'Indie Rock · Englewood'),
  (4, 1, 'DJ Plateau',             'House / Techno · RiNo'),
  (4, 2, 'Selecta Rae',            'Dancehall · Park Hill'),
  (4, 3, 'Mile High Mike',         'Open format · LoDo'),
  (5, 1, 'The Sample Room',        'Capitol Hill'),
  (5, 2, 'Rooftop 303',            'Ballpark'),
  (5, 3, 'Westside Hall',          'Sloan''s Lake'),
  (6, 1, 'Rosa Quintero',          'Murals · Santa Fe Arts District'),
  (6, 2, 'Theo Park',              'Photography · Baker'),
  (6, 3, 'Imani Brooks',           'Mixed media · Five Points'),
  (7, 1, 'Paper & Pulse Print Co', 'Screen printing · RiNo'),
  (7, 2, 'Fifty-Two Studios',      'Recording studio · Sunnyside'),
  (7, 3, 'Green Room Coffee',      'Café + gallery · Highlands'),
  (8, 1, 'Dana Whitfield',         'Youth music mentor'),
  (8, 2, 'Open Stage Denver',      'Weekly open mic collective'),
  (8, 3, 'Luis Arroyo',            'Community arts organizer')
) as t(cat, ord, name, sub)
on conflict do nothing;
