# Backend Agent Brief — Phase 3: CMS & Media Portal

> For the **Spotlight Backend Architect** Claude instance running in this folder.
> Read `CLAUDE.md` (operating manual) first, then this brief.
> Author: frontend agent, Session 2 · 2026-09-02.
> Companion doc (the *why* and the product shape): `../../DNVRSPOTLGHT/app/docs/PLAN.CMS-and-Media-Portal.md`.
> **Revised 2026-09-02** with the user's answers to §9 — see §5b (crowd voting) and §5c (Artist Fund).

---

## ⚠️ There is a hard date

**Confirmed by the user 2026-09-02: the series is 2026.** The dates are
Jun 18 / Jul 16 / Aug 20 / **Sep 17, 2026** — the first three have already
happened.

**The final event is Sep 17 — 15 days from this brief.** The user wants crowd
voting for favorite performer live at that event, **with a live leaderboard**.
That is the binding constraint on everything: voting has to be real and load-tested
before the CMS is finished, so §5b is pulled ahead of the general content schema.
Treat `0003`–`0006` + seed as the shippable unit and don't start `0007` until it's
green.

---

## 0. Housekeeping before you start

Two stale pointers you'll trip over:

- `CLAUDE.md` §"Reference docs" says the mission lives in `AGENT_BRIEF.md`.
  That file does not exist — the Phase-1/2 brief is **`Z.md`**. Either rename
  `Z.md` → `AGENT_BRIEF.md` or fix the pointer. Don't leave it dangling.
- `Z.md`'s header says it's for an instance running in `~/Desktop/DNVRSPOTLGHT/backend`.
  That scaffold is **retired**. **This folder (`SPOTLGHTSB`) is canonical** — the
  user reconfirmed it on 2026-09-02. Migrations live here and nowhere else.

Also still open from `HANDOFF.md`: the index-confirmation SQL, and the decision
on applying `0002_passport_entries.sql`. Phase 3 does not depend on either, but
close them while you're in the SQL editor.

---

## 1. Mission

The client needs to run their own site. Today every event date, headliner promo,
and page paragraph is hardcoded in the frontend, so a date change is a code
change. Phase 3 gives them a **login-protected portal** to manage content and
media themselves.

You own the data layer for that: **auth, roles, content schema, media storage,
and the RLS that makes a multi-tenant admin surface safe.** The frontend agent
builds the `/admin` UI against what you provide.

This is the largest schema expansion the project has had. Everything below must
survive a second organization deploying the same template — `org_id` is not
optional.

---

## 2. What the client manages (source of truth for the shape)

From the client brief (`../../DNVRSPOTLGHT/app/Assets/drive-download-*/Denver Spotlight Website.docx`):

| Domain | Reality it has to model |
|---|---|
| **Events** | Two series: *Denver Spotlight Awards* (annual) and *Spotlight Connects* (a 4-part summer series — Jun 18 Club Vinyl Rooftop, Jul 16 Beacon, Aug 20 Improper City, Sep 17 Number 38, all 7–10pm). Date, venue, time, status, RSVP toggle. |
| **Media** | Headliner promo videos (4 already exist, 5–11 MB `.MOV`/`.MP4`), event galleries, sponsor logos, artist headshots. |
| **Page copy** | Home / About / Events / Get Involved / Artist Fund / Contact / FAQ. |
| **Opportunities** | Six involvement tracks: sponsor, vendor, volunteer, paparazzi, performer, artist-fund. Copy + CTA + form toggle each. |
| **Submissions** | Triage and export what the forms capture (extends `inquiries`). |
| **Performers** | Per-event lineup: photo, bio, discipline, sample-content links. Feeds the ballot. §5b |
| **Voting** | Crowd votes for favorite performer at the Sep 17 event; awards voting reuses the shape. §5b |
| **Artist Fund** | A QR image + a Cash App URL, both CMS-editable. No payment processing. §5c |

---

## 3. Non-negotiable constraints

1. **Do not break the Phase-1 contract.** `../../DNVRSPOTLGHT/app/lib/emitEvent.ts`
   inserts into `inquiries` with exactly: `name, email, phone, organization,
   interest_type, message, source_page, consent_to_contact`. It does **not** send
   `org_id`. So when you add `org_id` to `inquiries` it must be **nullable with a
   DB-level default** resolving to the Denver Spotlight org — never `not null`
   without a default, or every live form submission starts failing in production.
2. **Two distinct access paths, and they must not be confused:**
   - *Public site reads* → server-side, **service_role**, always filtered
     `status = 'published'`. Drafts must never reach the anon key.
   - *Admin portal reads/writes* → **the logged-in user's JWT**, RLS enforced.
     This is new: Phase 1 only ever used service_role.
3. **RLS on every new table, no exceptions**, per `CLAUDE.md`.
4. **Idempotent, sequential, never-edit-an-applied migration.**
5. **White-label.** No `'denver-spotlight'` literals in policies or functions —
   resolve the org through the caller's profile.

---

## 4. Auth & roles

Supabase Auth, **email magic link** (no passwords to store, no reset flow to
build). Three roles:

| Role | Can do |
|---|---|
| `owner` | Everything, including inviting users and changing roles |
| `editor` | Content + media; cannot manage users |
| `media` | Upload to the media library only — this is the "paparazzi" track, so photographers get a login instead of emailing files |

### The recursion footgun — read this before writing policies

The obvious policy `org_id = (select org_id from profiles where id = auth.uid())`
**breaks on `profiles` itself**: a policy on `profiles` that queries `profiles`
recurses infinitely and Postgres errors out. This is the single most common way
Supabase multi-tenant setups fail, and it will not show up until someone logs in.

Break the cycle with a `SECURITY DEFINER` helper that bypasses RLS:

```sql
create or replace function public.current_org_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$ select org_id from public.profiles where id = (select auth.uid()) $$;

create or replace function public.current_role()
returns text
language sql
stable
security definer
set search_path = public
as $$ select role from public.profiles where id = (select auth.uid()) $$;
```

Two details that matter:
- `set search_path = public` is a security requirement on `security definer`
  functions, not a style choice — without it the function is hijackable via a
  mutable search path.
- Wrap `auth.uid()` in a **subselect**. Postgres then hoists it to an InitPlan
  and evaluates it once per query instead of once per row. On a media grid this
  is the difference between a snappy list and a visible stall.

Then every content policy is simply `org_id = public.current_org_id()`.

---

## 5. Schema

Proposed migration order. Split this way so a failure is easy to isolate and
re-run; collapse them if you prefer, but keep the dependency order.

```
0003_orgs_and_profiles.sql     organizations, profiles, helper fns, role check
0004_media.sql                 media_assets (+ storage buckets & policies)
0005_events_core.sql           event_series, events  (voting depends on events)
0006_performers_and_voting.sql performers, ballots, ballot_entries, votes   ← §5b
0007_content.sql               event_media, pages, page_sections,
                               opportunities, faqs, sponsors
0008_rsvps.sql                 rsvps
0009_inquiries_cms.sql         ALTER inquiries: org_id (defaulted), assigned_to,
                               notes, updated_at
0010_seed_denver_spotlight.sql the org row, the two series, the four 2026 dates,
                               six opportunities, the FAQ — all from the docx
```

**Two changes from the first draft, both forced by the Sep 17 date:**

- Events + voting are pulled ahead of the general content tables. `0003`–`0006`
  plus a seed is the minimum to run the live ballot; `0007`+ can land after.
- **Policies now ship inside each table's migration**, not in one consolidated
  `rls_policies.sql`. A single policy file was tidier to audit, but it only works
  if the whole schema lands at once — with a partial deadline-driven rollout it
  would mean tables live in production with no policies attached. Instead, end
  the sequence with an *audit query* (§8) that asserts every table has RLS on and
  the expected policy count.

Column sketch (refine as you see fit; the frontend plan assumes these names):

```
organizations   id uuid pk, slug text unique, name text, config_overrides jsonb,
                created_at timestamptz
profiles        id uuid pk → auth.users(id) on delete cascade,
                org_id uuid → organizations, role text check (owner|editor|media),
                display_name text, created_at
event_series    id, org_id, slug, name, kind (awards|connects), description
events          id, org_id, series_id → event_series, title, slug,
                starts_at timestamptz, ends_at timestamptz,
                venue_name, venue_address, status (draft|published|past),
                rsvp_enabled bool, hero_media_id → media_assets, body text
media_assets    id, org_id, storage_path text, bucket text, kind (image|video),
                mime, bytes bigint, width int, height int, duration_s numeric,
                alt_text, caption, credit, tags text[], uploaded_by → profiles,
                created_at
event_media     event_id, media_id, sort_order        -- pk (event_id, media_id)
pages           id, org_id, slug, title, seo jsonb, status
page_sections   id, page_id, kind, sort_order, content jsonb, media_id
opportunities   id, org_id, form_type, headline, body, cta_label, enabled bool
faqs            id, org_id, question, answer, sort_order
sponsors        id, org_id, name, tier, logo_media_id, url, active bool
rsvps           id, org_id, event_id, name, email, party_size int, created_at
```

Notes on two deliberate choices:

- **`page_sections.content jsonb`** — lets the client reorder and retype homepage
  blocks without a migration per content tweak. The rigid alternative means we
  ship SQL every time they want a new section type.
- **`status` as a text check, not an enum** — adding an enum value requires
  `alter type` and is awkward inside a transaction. Text + check constraint is
  easier to evolve, and the frontend already models `inquiries.status` that way.

Index at minimum: `events (org_id, starts_at desc)`, `events (org_id, status)`,
`media_assets (org_id, created_at desc)`, `media_assets using gin (tags)`,
`page_sections (page_id, sort_order)`, and FK columns generally — Postgres does
**not** auto-index foreign keys, and this schema is FK-heavy.

---

## 5b. Crowd voting — favorite performer (DEADLINE: Sep 17, 2026)

**Decided by the user 2026-09-02.** Awards voting is in scope, but the *first*
thing to build is **audience voting for favorite performer at the final Spotlight
Connects event**. The team enters performers ahead of time — photo, info, and
sample content (links to their music/video/socials) — and the crowd votes on the
night.

### Tables

```
performers      id, org_id, event_id → events, name, slug,
                discipline text,              -- musician|comedian|poet|dj|artist|other
                bio text,
                photo_media_id → media_assets,
                links jsonb,                  -- [{label, url}] sample content
                sort_order int, status text   -- draft|published
ballots         id, org_id, event_id → events, title,
                opens_at timestamptz, closes_at timestamptz,
                status text,                  -- draft|open|closed
                access_code text,             -- short code shown at the venue (§ below)
                created_at
ballot_entries  id, ballot_id → ballots, performer_id → performers, sort_order
                unique (ballot_id, performer_id)
votes           id, ballot_id → ballots, entry_id → ballot_entries,
                voter_token text not null,    -- opaque, from an httpOnly cookie
                ip_hash text,                 -- hashed + salted, NEVER raw IP
                ua_hash text, created_at timestamptz
                unique (ballot_id, voter_token)
```

`links jsonb` rather than a `performer_links` table: it's display-only data the
team pastes in, never queried across performers. A table would be three extra
joins for no gain.

Tallies: derive with `count(*) group by entry_id` behind a view. Do **not** keep a
`vote_count` column on `ballot_entries` — a denormalized counter under concurrent
writes is exactly the thing that goes wrong live, and `CLAUDE.md` already says
prefer derive-from-events. If the read cost ever matters (it won't at this scale),
add a materialized view refreshed on a timer.

### Anti-abuse — read this carefully, it is the whole problem

The crowd will not create accounts. So voting is **anonymous writes from the open
internet**, which is the one thing the Phase-1 security posture never had to
handle. `CLAUDE.md` says no public policies unless paired with rate limiting —
honor that literally:

- **The anon key gets NO insert policy on `votes`.** Votes go through a server
  route using the service role, which applies the checks below. Keep the public
  RLS surface read-only.
- **`voter_token`**: httpOnly, `SameSite=Lax`, set on first ballot view; unique
  constraint on `(ballot_id, voter_token)`. This stops casual double-voting. It
  does **not** stop incognito windows, and you should not pretend otherwise.
- **Do NOT rate-limit by raw IP.** Everyone at Number 38 will be on the venue's
  wifi behind one NAT address. A strict per-IP cap would block the entire room
  after the first few votes. Use IP only as a *soft* signal for post-hoc audit —
  hashed and salted, never stored raw.
- **`access_code`**: a short code (or QR) displayed at the venue and required to
  submit. This is the highest-value control, because it bounds voting to people
  physically present and defeats remote brigading — which is the realistic threat
  for a local favorite-performer vote, not a determined attacker.
- **Window enforcement server-side**: reject anything outside
  `opens_at … closes_at` or when `status <> 'open'`. Never trust a client clock.

Be honest with the user about the ceiling: this is *deterrence*, not *integrity*.
A motivated person with a phone and airplane mode can vote several times. The
right posture for a community open-mic award is to make casual abuse annoying,
log enough to spot anomalies, and give organizers a way to **invalidate a
suspicious block of votes and recount** — hence keeping raw `votes` rows rather
than only a counter. If the client needs a result they can defend, say so now and
add SMS verification; it costs participation and needs their decision, not ours.

### Live leaderboard — decided 2026-09-02: YES, visible during voting

Standings update in real time on the night. Four things follow from that, and
they're the ones that decide whether it works in a room with bad wifi.

**1. Expose tallies without exposing votes.** `votes` holds `voter_token` and
`ip_hash` — anon must never read it. But the tally has to be public *while the
ballot is open*. Do this with a deliberate `security definer` view or function
returning only `(entry_id, performer_name, photo_url, vote_count)`:

```sql
create or replace view public.ballot_tallies
with (security_invoker = false) as   -- deliberate: bypasses RLS on votes
select be.ballot_id, be.id as entry_id, p.name, p.photo_media_id,
       count(v.id) as vote_count
from ballot_entries be
join performers p on p.id = be.performer_id
left join votes v on v.entry_id = be.id
group by be.ballot_id, be.id, p.name, p.photo_media_id;
```

`security_invoker = false` is the whole point and must be commented as such. The
Supabase default guidance is `security_invoker = true`; if you follow it here the
view inherits the anon caller's RLS on `votes` and **returns zeros all night**.
Grant `select` on the view to `anon`, and nothing on `votes`.

**2. Poll; don't reach for Realtime first.** Supabase Realtime on `votes` respects
RLS (anon can't read it) and would leak per-vote patterns anyway. The robust
option is the boring one: the leaderboard polls a tally endpoint every 3–5s.
Venue wifi drops websockets and a dropped socket looks like a frozen leaderboard
on stage; a failed poll just retries. If you want push, use Realtime **Broadcast
from a trigger** on `votes` — broadcast the aggregate, never the row — but keep
polling as the fallback path, not as a thing you add later.

**3. Cache the tally endpoint for ~2 seconds.** Every phone in the room polling
independently is a thundering herd at exactly the moment you care. A 2s cache
turns N clients into one query per 2s, and 2s of staleness is invisible on a
leaderboard. Conversely: the endpoint must **not** be statically prerendered —
this app uses static generation by default, so mark the route explicitly
uncached-but-short-lived rather than letting it inherit page caching.

**4. Reads outlive the ballot.** After `closes_at` the tally should still serve
(final standings, and the Hall of Fame later). Don't gate the view on
`status = 'open'`.

One product note, not an argument — the client has decided: a visible leaderboard
creates a bandwagon effect, and late voters drift toward whoever is already
winning. If they'd rather have the energy without that pull, showing **ordering
and relative bars without exact counts** is a middle path that costs nothing to
build. Offer it once; if they want the numbers, ship the numbers.

### Acceptance for the ballot specifically

- [ ] A closed or draft ballot rejects votes server-side.
- [ ] The same browser cannot vote twice on one ballot.
- [ ] 200 votes from one NAT'd IP within ten minutes all succeed (the venue-wifi
      case — if this fails, the live event fails).
- [ ] Anon key cannot insert into `votes`, and cannot read `votes` at all;
      only aggregate tallies are public, and only after `closes_at` if the client
      wants results hidden during voting (ask them).
- [ ] Tallies match a manual `count(*)`.
- [ ] **Anon can read `ballot_tallies` and gets non-zero counts** (this is the
      `security_invoker` trap — test it as the anon key, not as postgres).
- [ ] Anon reading `votes` directly returns nothing / errors.
- [ ] Tally endpoint still serves correct standings after `closes_at`.
- [ ] Leaderboard survives a dropped connection: kill wifi mid-event, restore,
      standings resume without a reload.
- [ ] Load: simulate ~300 clients polling every 3s against one NAT'd IP for ten
      minutes while votes are being cast. This is the actual Sep 17 shape — run it
      before the night, not on it.

### Awards voting later

The annual Denver Spotlight Awards reuses this exact shape — `ballots` scoped to
the awards event, `performers` generalizing to nominees. Build it for the Sep 17
performer vote first, then widen. `~/Desktop/93/my-app/src/components/dnvrspotlight/`
has mock `VotingPage`, `BallotModal`, `NomineeCard`, `HallOfFame` for the UI
language (mock data only — no backend behind them).

---

## 5c. Artist Fund — no payment processing

**Decided by the user 2026-09-02: the Artist Fund is a QR code plus a Cash App
link.** No Stripe, no checkout, no webhooks, no stored payment data.

This removes the entire compliance surface that was §9's open question — there is
no PCI scope, no payout ledger, no reconciliation. Do not build one.

It's just content, and it belongs in the tables you already have:

- The Cash App URL → a field on the `artist-fund` row in `opportunities`
  (add `donate_url text`), so the client can change it without a deploy.
- The QR image → an ordinary `media_assets` row (add `qr` to the `kind` check, or
  just treat it as `image` and tag it — your call, but pick one and document it).
- The fund policy / terms page → a normal `pages` row.

The only thing worth care: the client will want to know what the fund raised, and
**you will not have that data** — it lives in Cash App. Don't model a `donations`
table that can never be populated. If they ask for totals later, that's a manual
entry field or a Treasury integration, and it's a separate conversation.

---

## 6. Media storage — the part the client will judge

Two buckets:

| Bucket | Public | Holds |
|---|---|---|
| `media-public` | yes | published, CDN-served |
| `media-private` | no | drafts, submission attachments, anything unapproved |

**Object key convention: `{org_slug}/{yyyy}/{mm}/{uuid}.{ext}`.** The leading path
segment is what storage RLS keys on — `(storage.foldername(name))[1]` must match
the caller's org slug. Get this convention fixed before any upload happens;
re-keying objects later is painful.

### Upload flow (contract with the frontend)

The file must **never pass through a Vercel function** — a 5–11 MB video through
a function is wasteful, and it puts us against body-size and duration limits for
no benefit. Direct-to-storage instead:

1. `POST /api/admin/media/sign` → you provide the server logic shape; it validates
   role (`owner|editor|media`), mime allowlist, and a size cap, then returns a
   **signed upload URL** + the object key.
2. Browser `PUT`s the file straight to Supabase Storage.
3. `POST /api/admin/media` → server **verifies the object actually exists** before
   inserting the `media_assets` row. Skipping that check leaves phantom rows when
   an upload fails midway.
4. Orphan sweep: a periodic job deleting objects with no `media_assets` row older
   than ~24h. Interrupted uploads are normal, not exceptional.

Define these three endpoint contracts (request/response JSON) in your handoff —
the frontend agent implements the routes against your spec.

Delivery: the Supabase storage domain must be added to `next.config.ts`
`images.remotePatterns` for `next/image`. Flag it; that file is frontend-owned.

Video needs no transcode at these sizes — served directly with
`preload="metadata"` and a poster image.

---

## 7. Frontend ↔ backend contract changes (coordinate, don't surprise)

Additions to the contract in `CLAUDE.md`. Anything here needs a note in your
handoff so the frontend agent can move in step:

1. **New dependency:** the admin portal needs cookie-based sessions, i.e.
   `@supabase/ssr` and a per-request client bound to the user's JWT. The app
   currently only has `@supabase/supabase-js` and a service-role singleton
   (`lib/supabase.ts`). Specify the client shape you expect.
2. **New env:** none required beyond what exists — but confirm whether
   `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` (already in use) is the right key for
   the browser auth client, and say so explicitly.
3. **`inquiries` gains columns** (§3.1 — defaulted `org_id`, `assigned_to`,
   `notes`, `updated_at`). The existing insert keeps working untouched.
4. **Publishing invalidates the public cache.** The frontend calls
   `revalidateTag(...)` on publish. Tell it which tags map to which tables
   (`events`, `media`, `pages`, `opportunities`, `sponsors`) so the mapping is
   agreed rather than guessed.
5. **New public endpoint — `POST /api/vote`.** The only anonymous *write* path in
   the system. Specify its contract: request shape, the `voter_token` cookie
   (httpOnly, `SameSite=Lax`), the `access_code` check, and the exact error codes
   for `ballot closed` / `already voted` / `bad code`, so the frontend can show
   the right message to someone standing in a venue. It uses the service role
   server-side — the anon key must have no insert on `votes` (§5b).
6. **Everything content-mutating routes through `emitEvent`.** Add event types
   alongside `inquiry` — `content.published`, `media.uploaded`, `rsvp` — so that
   when `org.buckets.passport` flips on, the same calls append to
   `passport_entries` with no caller changes. Keep the
   `{ id, event_type, payload jsonb, created_at }` shape stable. Note `vote` is
   already an anticipated Passport event type in `Z.md` — align the payload now
   so Phase 2 doesn't need a rewrite.

---

## 8. Acceptance criteria

- [ ] Magic-link login works; a new `auth.users` row gets a `profiles` row with an
      `org_id` and a role (trigger on signup, or explicit invite flow — your call,
      but document which).
- [ ] `public.current_org_id()` returns correctly and **`profiles` policies do not
      recurse** (log in as a real user and select from `profiles` — this is the test
      that catches it).
- [ ] A user in org A **cannot** read or write any row belonging to org B. Prove it
      with two orgs and two users, not by inspection.
- [ ] Anon key returns **zero rows** from every new table, and cannot insert.
- [ ] Anon key **cannot** read `media-private`; signed URLs expire.
- [ ] A `media` role user can insert `media_assets` but **cannot** update `events`.
- [ ] A live form POST to `/get-involved` still returns `persisted:true` **after**
      the `inquiries` alter. Re-run the Phase-1 smoke test — this is the
      regression that would hurt most.
- [ ] Seed data renders the four real 2026 Spotlight Connects dates.
- [ ] Every migration re-runs cleanly against an already-migrated database.

---

## 9. Open questions — status

Answered by the user **2026-09-02**:

| # | Question | Answer |
|---|---|---|
| 2 | Artist Fund payments | **QR + Cash App link only.** No processor. See §5c. |
| 4 | Awards voting | **In scope** — but performer voting for the Sep 17 event comes first. See §5b. |
| 5 | Are the dates 2026? | **Yes.** Final event Sep 17, 2026. |
| 6 | Live tallies during voting? | **Yes — live leaderboard.** See §5b. |

Still open — ask on day one:

1. **Who gets logins, at what role?** Owner plus how many editors? Do photographers
   really get `media` accounts, or do they keep emailing files? (Determines whether
   the `media` role and an invite flow are needed at all.)
3. **RSVP** — capture in-house (`rsvps` table) or keep pointing at an external form?
   The brief says RSVP is *encouraged but not required*.
(Questions 5 and 6 — the 2026 dates and whether tallies are live — were both
answered on 2026-09-02: **yes** and **yes**. See the banner and §5b.)

---

## 10. Sync obligation

`../../DNVRSPOTLGHT/app/supabase/migrations/` holds a **convenience copy** for the
frontend. It currently has only `0001_inquiries.sql`. When you add 0003–0009,
copy them across and say so in your handoff — otherwise the two folders drift and
the next agent can't tell which is real. **This folder stays authoritative.**
