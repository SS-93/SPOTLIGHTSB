# Denver Spotlight — Backend (SPOTLGHTSB)

The Supabase backend layer for the Denver Spotlight platform (deployment #001 of
the white-label Community Organization Template). This folder **owns the Supabase
project**: schema migrations, Row Level Security, seed data, and — in Phase 2 —
the Edge Functions that make up the Buckets protocol layer.

It is intentionally **separate from the frontend** (`../app`, Next.js) so the
reusable backend/Buckets services aren't coupled to one organization's site.

- **Phase 1:** a single `inquiries` table that the frontend's `/api/inquiries`
  route writes to (via the service-role key), plus Resend email.
- **Phase 2+:** `passport_entries` event log + Trinity projections (MediaID DNA,
  Treasury, Coliseum) and content systems, all gated behind `org.buckets.*`
  flags in the frontend.

## Layout

```
supabase/
  config.toml                 # supabase init output (project_id = SPOTLGHTSB)
  migrations/
    0001_inquiries.sql        # Phase 1 — APPLY THIS FIRST
  functions/                  # Phase 2 Deno edge functions (empty for now)
docs/
  NEXT_STEPS.Supabase.md      # step-by-step SB bring-up runbook (read this next)
.env.example                  # env contract (copy to .env; never commit real keys)
CLAUDE.md                     # operating manual (role, contract, conventions)
AGENT_BRIEF.md                # mission + Phase 1/2 task list
HANDOFF.md                    # what to paste into Vercel + what's verified/open
```

**Bring it live:** follow `docs/NEXT_STEPS.Supabase.md`.

## Quick start (the human does the credentialed steps)

1. Create the Supabase project (you), grab the project ref + keys.
2. `supabase link --project-ref <ref>` in this folder.
3. Apply `supabase/migrations/0001_inquiries.sql` via `supabase db push` **or**
   the Dashboard SQL Editor (fall back to the editor if the pooler errors).
4. Add the env vars from `HANDOFF.md` to Vercel + `../app/.env.local`.
5. Submit the live `/get-involved` form and confirm a row in `inquiries`.

**Start here:** read `AGENT_BRIEF.md` (mission + tasks) and `CLAUDE.md`
(operating manual). Frontend seam: `../app/lib/emitEvent.ts` and
`../app/app/api/inquiries/route.ts`.
# SPOTLIGHTSB
