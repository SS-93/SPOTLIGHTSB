# Handoff — Denver Spotlight Backend (Phase 1)

_Last updated: 2026-06-18 · build folder: `~/Desktop/DNVRSPOTLGHTSB/SPOTLGHTSB`_

## What this folder provides

A self-contained Supabase backend scaffold owning the Phase 1 data contract for
the live interest forms. No real secrets are committed.

| Item | Status |
|------|--------|
| `supabase/config.toml` (`supabase init`, project_id `SPOTLGHTSB`) | ✅ done |
| `supabase/migrations/0001_inquiries.sql` (table + indexes + RLS) | ✅ authored |
| `supabase/functions/` (Phase 2 placeholder) | ✅ created |
| `.env.example`, `.gitignore` (secrets ignored) | ✅ done |
| Frontend↔backend contract verified against `../app` seam | ✅ confirmed |
| Supabase project **created + linked** | ⏳ needs your credentials |
| Migration **applied** to a live project | ⏳ blocked on link |
| End-to-end smoke test (form → row → email) | ⏳ blocked on env |

## Contract verification (done)

Checked the backend schema against the frontend seam files:

- `../app/lib/emitEvent.ts` inserts into `inquiries` with exactly:
  `name, email, phone, organization, interest_type, message, source_page,
  consent_to_contact` — **matches** `0001_inquiries.sql`. (Server defaults
  `id, created_at, status` are set by the table.)
- `../app/app/api/inquiries/route.ts` validates then calls `emitEvent`; email is
  best-effort and never fails the submission.
- Phase 2 `passport_entries` append shape `{ event_type, payload }` matches the
  documented event-log table. **No frontend changes required.**

## What you need to do (credentialed steps)

1. **Create the Supabase project** and from Project Settings → API / General copy:
   - Project ref, Project URL, `anon` key, `service_role` key, DB pooler URL.
   - Put them in a local `.env` here (copy `.env.example`) — never commit it.
2. **Link + apply the migration** from this folder:
   ```bash
   supabase link --project-ref <YOUR_REF>
   supabase db push          # if pooler errors, paste 0001_inquiries.sql into
                             # the Dashboard SQL Editor instead
   ```
3. **Verify** in the Dashboard:
   - Table `inquiries` exists with the 11 contract columns.
   - RLS is **enabled** and there are **no policies** (anon has no access).
   - Indexes `inquiries_created_at_idx`, `inquiries_interest_type_idx` present.

## Env to set in Vercel (frontend project) + `../app/.env.local`

Names only — paste the real values you copied above.

| Var | Where it comes from | Used by |
|-----|---------------------|---------|
| `NEXT_PUBLIC_SUPABASE_URL` | Supabase Project URL | frontend client + admin |
| `SUPABASE_SERVICE_ROLE_KEY` | Supabase service_role key | `/api/inquiries` insert (bypasses RLS) |
| `RESEND_API_KEY` | Resend dashboard | frontend email send |
| `CONTACT_FROM_EMAIL` | e.g. `onboarding@resend.dev` (fast, no DNS) or `Denver Spotlight <info@denverspotlight.org>` (needs verified domain) | frontend email |
| `CONTACT_FORWARD_TO` | inbox that receives notifications | frontend email |

**Email note:** for the fastest live capture without DNS setup, use
`CONTACT_FROM_EMAIL=onboarding@resend.dev` (Resend sends notifications to the
account owner). Full branded sending needs `denverspotlight.org` verified in
Resend (SPF/DKIM).

## Final smoke test (after env is set)

Submit the live `/get-involved` form, then confirm:
- a new row appears in `inquiries`, and
- the notification email arrives at `CONTACT_FORWARD_TO`.

When the frontend is in dev mode without Supabase env, `emitEvent` logs and
returns `{ persisted: false, devMode: true }` instead of throwing — so a
"devMode: true" API response means env isn't wired yet.

## Phase 2 (when you flip `org.buckets.*`)

Ready but **not yet applied** (kept out of the migrations dir to avoid
auto-applying before you say go). Add as `0002_passport_entries.sql`:

```sql
create table if not exists passport_entries (
  id uuid primary key default gen_random_uuid(),
  event_type text not null,        -- inquiry | vote | rsvp | donation | ...
  payload jsonb not null,
  created_at timestamptz not null default now()
);
create index if not exists passport_entries_type_idx on passport_entries (event_type);
create index if not exists passport_entries_created_idx on passport_entries (created_at desc);
alter table passport_entries enable row level security;
```

Then: background processor (Edge Function) → projections (MediaID / Treasury /
Coliseum), and the Phase 2 read endpoints. See `AGENT_BRIEF.md` §"Phase 2".

## Open items

- [ ] Supabase project created + linked (you).
- [ ] `0001_inquiries.sql` applied + verified live.
- [ ] Env vars set in Vercel + `../app/.env.local`.
- [ ] End-to-end smoke test passes.
- [ ] Note: the original scaffold also exists at `~/Desktop/DNVRSPOTLGHT/backend`;
      this `SPOTLGHTSB` folder is the active build. Pick one as canonical to
      avoid drift.
