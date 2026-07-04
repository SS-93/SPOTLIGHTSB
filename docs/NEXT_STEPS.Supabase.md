# Next Steps — Supabase (SB) Bring-Up

Actionable runbook to take this backend live. Run everything from this folder
(`~/Desktop/DNVRSPOTLGHTSB/SPOTLGHTSB`). The frontend already reads these env
vars and **degrades gracefully** until set — forms work in the UI; submissions
just aren't persisted/emailed until SB is wired.

> Scope: Phase 1 (the `inquiries` table) end-to-end. Phase 2 (`passport_entries`
> + processors + projections) is at the bottom, gated behind `org.buckets.*`.

---

## 0. Prerequisites

- [ ] Supabase CLI installed (`supabase --version`) — already present here.
- [ ] A Supabase account (https://supabase.com).
- [ ] A Resend account (https://resend.com) for email.
- [ ] `cp .env.example .env` in this folder (never commit `.env`).

---

## 1. Create the Supabase project

1. New project at https://supabase.com — pick a region close to Denver users.
2. From **Project Settings → API / General**, copy into your local `.env`:
   - Project ref → `SUPABASE_PROJECT_REF`
   - Project URL → `NEXT_PUBLIC_SUPABASE_URL`
   - `anon` public key → `SUPABASE_ANON_KEY`
   - **`service_role` secret** → `SUPABASE_SERVICE_ROLE_KEY` (server-only!)
   - Connection string (pooler) → `SUPABASE_DB_URL`

---

## 2. Link + apply the migration

```bash
supabase link --project-ref <YOUR_REF>
supabase db push
```

If `db push` hits **pooler / IPv6 errors** (a known issue), fall back to either:

- **Dashboard SQL Editor** — paste the contents of
  `supabase/migrations/0001_inquiries.sql` and run; or
- **psql** with the pooler string:
  ```bash
  psql "$SUPABASE_DB_URL" -f supabase/migrations/0001_inquiries.sql
  ```

---

## 3. Verify the schema (acceptance)

In the Dashboard (Table Editor + Auth → Policies) or via SQL, confirm:

- [ ] Table `inquiries` exists with all 11 columns:
      `id, created_at, name, email, phone, organization, interest_type,
      message, status, source_page, consent_to_contact`.
- [ ] **RLS is enabled** and there are **no policies** (anon has zero access).
- [ ] Indexes `inquiries_created_at_idx` and `inquiries_interest_type_idx` exist.

Quick SQL check:
```sql
select column_name from information_schema.columns where table_name = 'inquiries';
select relrowsecurity from pg_class where relname = 'inquiries';   -- expect: t
select indexname from pg_indexes where tablename = 'inquiries';
```

---

## 4. Wire env (Vercel + local frontend)

Add these to the **Vercel project** (Production + Preview) and to
`../app/.env.local` for local dev. Values only — names below:

| Var | Source |
|-----|--------|
| `NEXT_PUBLIC_SUPABASE_URL` | Supabase Project URL |
| `SUPABASE_SERVICE_ROLE_KEY` | Supabase service_role secret (bypasses RLS) |
| `RESEND_API_KEY` | Resend dashboard |
| `CONTACT_FROM_EMAIL` | `onboarding@resend.dev` (fast, no DNS) or branded address |
| `CONTACT_FORWARD_TO` | inbox that receives form notifications |

`vercel env add <NAME>` (or paste in the dashboard), then redeploy.

---

## 5. Resend (email)

- **Fastest path, no DNS:** set `CONTACT_FROM_EMAIL=onboarding@resend.dev`.
  Resend delivers notifications to the account owner's address.
- **Branded sending:** verify `denverspotlight.org` in Resend (add SPF + DKIM
  records), then use `CONTACT_FROM_EMAIL="Denver Spotlight <info@denverspotlight.org>"`.

---

## 6. Smoke test (end-to-end)

1. With env set + deployed, open the live `/get-involved` form and submit.
2. Confirm a new row in `inquiries` (Dashboard → Table Editor).
3. Confirm the notification email arrives at `CONTACT_FORWARD_TO`.

Reading the API response helps diagnose:
- `{ persisted: true }` → DB write succeeded.
- `{ devMode: true }` → Supabase env isn't wired (frontend in dev fallback).
- `{ emailed: false }` → email step failed (submission still saved; check
  `RESEND_API_KEY` / from-address verification).

**Phase 1 done when:** real row appears + email arrives + RLS shows no public access.

---

## 7. Phase 2 (only when you flip `org.buckets.*`)

Add `supabase/migrations/0002_passport_entries.sql`:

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

Then: `supabase db push`, set `org.buckets.enabled = true` + `org.buckets.passport
= true` in the frontend `config/organization.ts`, and `emitEvent()` starts
appending events automatically. Next come the background processor (Edge
Function) and projection tables (MediaID / Treasury / Coliseum) — see
`AGENT_BRIEF.md` §"Phase 2" and `backend_structure_document.md` §4.

---

## Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| `db push` hangs / IPv6 error | Use Dashboard SQL Editor or psql with pooler URL (step 2). |
| Form returns `devMode: true` | `NEXT_PUBLIC_SUPABASE_URL` / `SUPABASE_SERVICE_ROLE_KEY` missing in the deployed env. |
| Insert fails with RLS error | The frontend must use the **service_role** key, not anon. |
| No email but row saved | Check `RESEND_API_KEY` and that the from-address is verified (or use `onboarding@resend.dev`). |
| Anon client can read rows | A public policy was added — remove it; service role is the only writer. |
