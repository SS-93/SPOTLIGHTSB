# Handoff — Denver Spotlight Backend

_Last updated: 2026-07-04 · build folder: `~/Desktop/DNVRSPOTLGHTSB/SPOTLGHTSB`_
_Live project ref: `ouhqiyosgljryivhmquv` ("SS-93's Project", us-east-2)_

## ✅ Phase 1 — VERIFIED LIVE (2026-07-04)

Interest-form capture is in production. A live `/get-involved` POST returned
`persisted:true` + `emailed:true` and a row was confirmed in `inquiries`.
Backend verification below was run against the production project via PostgREST.

| Check | Result |
|-------|--------|
| `inquiries` table exists, contract columns | ✅ all 11: `id, created_at, name, email, phone, organization, interest_type, message, status, source_page, consent_to_contact` |
| service_role read (bypasses RLS) | ✅ returned the live row |
| **anon SELECT** (publishable key) | ✅ `HTTP 200 []` — RLS filters all rows; anon reads nothing |
| **anon INSERT** (publishable key) | ✅ `HTTP 401 · 42501 "new row violates row-level security policy"` — proves RLS **enabled** AND **no permissive public policy** |
| End-to-end (form → row → email) | ✅ `persisted:true` + `emailed:true`, row confirmed |
| Indexes `inquiries_created_at_idx`, `inquiries_interest_type_idx` | ⏳ **needs 1 SQL confirmation** (REST can't see catalog) — see below |

**First row / smoke test:** `Smoke Test <dmstest49@gmail.com>`, `status=new`,
`created_at 2026-07-04T22:39:03Z`, `id d44eda21-e556-49ce-9acf-1d144fb2181e`.
**Deleted 2026-07-04** for a clean table — `inquiries` now empty (`count = 0`).
Re-submitting the live form recreates a row anytime.

### One open verification (indexes + catalog-level RLS)
PostgREST can't read `pg_catalog`, and the Supabase mgmt token is in the macOS
keychain (not extractable non-interactively). Run this once in the **Dashboard →
SQL Editor** to confirm the indexes (RLS + no-policy are already proven above):

```sql
-- expect: rls_enabled = t | policy_count = 0 | two index rows
select 'rls_enabled' k, relrowsecurity::text v from pg_class where oid = 'public.inquiries'::regclass
union all select 'policy_count', count(*)::text from pg_policies where schemaname='public' and tablename='inquiries'
union all select 'index:'||indexname, indexdef from pg_indexes where schemaname='public' and tablename='inquiries'
order by 1;
```

If the two `inquiries_*_idx` rows are missing (e.g. the table was applied from a
version without them), the fix is idempotent — just run the index lines from
`supabase/migrations/0001_inquiries.sql`:

```sql
create index if not exists inquiries_created_at_idx on inquiries (created_at desc);
create index if not exists inquiries_interest_type_idx on inquiries (interest_type);
```

## Env in use (Vercel + `../app/.env.local`) — confirmed populated

| Var | Notes |
|-----|-------|
| `NEXT_PUBLIC_SUPABASE_URL` | `https://ouhqiyosgljryivhmquv.supabase.co` |
| `SUPABASE_SERVICE_ROLE_KEY` | legacy service_role JWT (server-only; bypasses RLS) |
| `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` | new `sb_publishable_…` anon key (browser-safe) |
| `RESEND_API_KEY`, `CONTACT_FROM_EMAIL`, `CONTACT_FORWARD_TO` | email send (frontend) |

> Note: the frontend currently reads `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` (new
> key format) via `@supabase/ssr`. The Phase 1 write path uses the service_role
> key server-side, which is what makes the RLS-protected insert work.

## Phase 2 — PREPPED, NOT ENABLED

- `supabase/migrations/0002_passport_entries.sql` is **drafted** (append-only
  event log, RLS on, no policies). **Not applied.** Applying it is safe/inert —
  it only becomes active once the frontend flips `org.buckets.passport`.
- Still to build when Phase 2 turns on: background processor (Edge Function) →
  projections (MediaID / Treasury / Coliseum), and read endpoints
  (`/api/events`, `/api/leaderboards`, `/api/profiles`, `/api/donations`).
  See `AGENT_BRIEF.md` §"Phase 2".

## Open items

- [ ] Run the index-confirmation SQL above (only remaining Phase 1 check).
- [ ] Decide when to apply `0002_passport_entries.sql` (gated on frontend flag).
- [ ] Housekeeping: an older scaffold exists at `~/Desktop/DNVRSPOTLGHT/backend`;
      this `SPOTLGHTSB` folder is canonical — retire the other to avoid drift.
      (User reconfirmed 2026-09-02: **all migrations live here.**)
- [ ] Housekeeping: `CLAUDE.md` pointed at a non-existent `AGENT_BRIEF.md`; the
      Phase-1/2 brief is `Z.md`. Pointer fixed 2026-09-02 — consider renaming.

## Phase 3 — CMS & MEDIA PORTAL (briefed 2026-09-02, not started)

The client needs to manage their own events, media, and page copy. Full brief:
**`AGENT_BRIEF.CMS.md`** (this folder). Product context:
`../../DNVRSPOTLGHT/app/docs/PLAN.CMS-and-Media-Portal.md`.

Scope: Supabase Auth (magic link) + `profiles`/roles, `organizations`,
content tables (events, media, pages, opportunities, sponsors, faqs, rsvps),
Storage buckets with signed direct uploads, and org-scoped RLS throughout —
migrations `0003`–`0009`.

Two things to internalize before writing SQL:
- Adding `org_id` to `inquiries` **must** be nullable-with-default, or the live
  production form breaks (the frontend insert doesn't send it).
- RLS on `profiles` recurses if its own policy queries `profiles`. Use the
  `security definer` helper in the brief §4.
