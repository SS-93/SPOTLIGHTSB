-- Denver Spotlight — Phase 2 Passport event log (Buckets protocol layer).
--
-- STATUS: DRAFTED, NOT YET APPLIED. Safe to apply anytime — the table is inert
-- until the frontend flips `org.buckets.passport` (see ../app/config/organization.ts
-- and lib/emitEvent.ts). Creating it does NOT "enable" Phase 2 on its own; it just
-- makes the append target exist. Apply via `supabase db push` or the SQL Editor
-- when the user says go.
--
-- Shape is a hard contract with emitEvent(): { event_type, payload jsonb }.
-- Idempotent + append-only, matching 0001 conventions.

create extension if not exists "pgcrypto";

create table if not exists passport_entries (
  id uuid primary key default gen_random_uuid(),
  event_type text not null,        -- inquiry | vote | rsvp | donation | ...
  payload jsonb not null,
  created_at timestamptz not null default now()
);

create index if not exists passport_entries_type_idx on passport_entries (event_type);
create index if not exists passport_entries_created_idx on passport_entries (created_at desc);

-- RLS on, NO public policies — same posture as inquiries. Only the service role
-- (server-side emitEvent + Phase 2 edge-function processor) writes/reads.
alter table passport_entries enable row level security;
