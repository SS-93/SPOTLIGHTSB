# Backend Agent Brief — Denver Spotlight

> For a fresh Claude instance running in `~/Desktop/DNVRSPOTLGHT/backend`.
> Read `CLAUDE.md` (operating manual) first, then this brief. Author: Session 1
> frontend agent, 2026-06-18.

---

## Mission

Stand up and own the **Supabase backend** for Denver Spotlight so that:
1. **Now (Phase 1):** the live site's interest forms capture data and trigger
   email — i.e. the `inquiries` table exists with correct RLS, and the env
   contract is documented for the user to wire into Vercel.
2. **Soon (Phase 2):** the backend is ready to become a full Buckets node —
   `passport_entries` event log + background processor + Trinity projections —
   switched on per-deployment via the frontend's `org.buckets.*` flags.

You are **not** building the frontend. You provide the data/protocol layer the
frontend already calls. Preserve the **frontend ↔ backend contract** in
`CLAUDE.md`.

---

## Context you must load first

1. `CLAUDE.md` (this folder) — role, contract, conventions, guardrails.
2. `../app/agents/SESSION_NOTES.md` — full project memory / what's built.
3. `../app/docs/planning-bundle/backend_structure_document.md` — schema, API,
   event flow (authoritative backend spec).
4. `../app/docs/planning-bundle/security_guideline_document.md` — security reqs.
5. `../app/docs/PRD.Denver-Spotlight.v2.md` — vision / Buckets ecosystem framing.
6. Skim the frontend seam `../app/lib/emitEvent.ts` and `../app/app/api/inquiries/route.ts`
   so you match what the frontend expects.

---

## Phase 1 tasks (do these first)

1. **Create / link the Supabase project.**
   - `supabase init` (generates `supabase/config.toml`), then
     `supabase link --project-ref <ref>`.
   - If `supabase db push` hits pooler errors, apply SQL via the Dashboard SQL
     Editor or `psql` (see CLAUDE.md tooling note).
2. **Apply `supabase/migrations/0001_inquiries.sql`.**
   - Verify: table `inquiries` exists with the contract columns; RLS enabled;
     indexes present; no public policies.
3. **Document the env contract** the user adds in Vercel (and locally in
   `../app/.env.local`): `NEXT_PUBLIC_SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`.
   Put the actual values guidance in a short `HANDOFF.md` you create here (do
   NOT commit real keys).
4. **(Email is frontend-side already)** Confirm the Resend env contract
   (`RESEND_API_KEY`, `CONTACT_FROM_EMAIL`, `CONTACT_FORWARD_TO`). For the
   fastest live capture without DNS, `CONTACT_FROM_EMAIL=onboarding@resend.dev`
   sends team notifications to the account owner's email; full sending needs
   `denverspotlight.org` verified in Resend (SPF/DKIM).
5. **Smoke test:** with env set, submit the live form's `/get-involved` and
   confirm a row lands in `inquiries` and the notification email arrives.

**Phase 1 acceptance:**
- [ ] `inquiries` table live with correct columns + RLS, no public access.
- [ ] Service-role insert from the frontend succeeds (real row appears).
- [ ] Env contract documented; user knows exactly what to paste into Vercel.
- [ ] A test submission is captured end-to-end (DB row + email).

---

## Phase 2 tasks (when the user says go / flips `org.buckets.*`)

1. **`passport_entries`** append-only event log:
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
   (Migration `0002_passport_entries.sql`.) This is what `emitEvent()` appends to
   when `org.buckets.passport === true`.
2. **Background processor** (Edge Function): read unprocessed Passport events →
   route to projections (MediaID / Treasury / Coliseum). Idempotent; tracks
   per-system processed state. Reference the existing Buckets processor at
   `~/Desktop/93/my-app/src/lib/passport/processor.ts` (verify; partially stubbed).
3. **Projection tables** as features turn on: `coliseum_leaderboards` (vote
   tallies for Awards), `mediaid_profiles` (artist directory; pgvector for DNA
   similarity), `treasury_*` (Artist Fund donations + splits via Stripe Connect).
4. **Phase 2 API endpoints** the frontend will call: `POST /api/events`,
   `GET /api/leaderboards`, `GET /api/profiles`, `POST /api/donations`
   (see backend_structure_document.md §4).
5. **Privacy/compliance:** data deletion/export workflow against `inquiries` /
   `passport_entries`; consent logging.

**Phase 2 acceptance (per feature):**
- [ ] Event appended to `passport_entries` on the relevant action.
- [ ] Processor updates the right projection idempotently.
- [ ] Frontend read endpoint returns correct projected data.
- [ ] RLS correct; no PII exposed to anon clients.

---

## Guardrails (repeat of the important ones)

- Don't modify frontend UI. Coordinate any schema change that affects
  `emitEvent.ts` / `/api/inquiries`.
- RLS on; service role is the server writer; no public write policies without
  rate limiting.
- Idempotent, append-only migrations; never edit an applied one.
- No real secrets in committed files. Generalize for multi-org (no hardcoded
  "Denver Spotlight" in schema).
- Track your work with `aidev` (see CLAUDE.md).

---

## When done / handing back

Create `HANDOFF.md` in this folder summarizing: what you provisioned (project
ref, tables, functions), the exact env values the user must set in Vercel
(names only, not secret values), what you tested, and any open items. Update
`../app/agents/SESSION_NOTES.md` §4/§6 if backend status changes affect the
frontend roadmap.

---

## Starter prompt (paste into the new Claude instance)

```
You are the Spotlight Backend Architect for the Denver Spotlight platform.
Your working directory is ~/Desktop/DNVRSPOTLGHT/backend.

Read, in order: CLAUDE.md and AGENT_BRIEF.md in this folder, then
../app/agents/SESSION_NOTES.md and ../app/docs/planning-bundle/backend_structure_document.md.

Then execute Phase 1 of AGENT_BRIEF.md: set up/confirm the Supabase project,
apply 0001_inquiries.sql, verify the table + RLS, and produce a HANDOFF.md with
the exact env vars I need to add in Vercel to make the live /get-involved form
capture data + send email. Do not modify the frontend UI. Confirm the
frontend↔backend contract before changing any schema. Track your work with
`aidev start --project "Denver Spotlight Backend" --client "Denver Spotlight"`.

I will handle creating the Supabase/Resend accounts and pasting credentials; ask
me for anything you need.
```
