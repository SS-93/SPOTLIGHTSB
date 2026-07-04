-- Denver Spotlight — Phase 1 operational table for form submissions.
-- AUTHORITATIVE copy lives in the backend (backend owns the schema).
-- Apply via Supabase SQL Editor or `supabase db push`.
-- Idempotent + append-only: never edit after it's applied — add a new migration.

create extension if not exists "pgcrypto";

create table if not exists inquiries (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  name text,
  email text,
  phone text,
  organization text,
  interest_type text,
  message text,
  status text default 'new',         -- new | contacted | approved | archived
  source_page text,
  consent_to_contact boolean
);

create index if not exists inquiries_created_at_idx on inquiries (created_at desc);
create index if not exists inquiries_interest_type_idx on inquiries (interest_type);

-- RLS enabled with NO public policies. The frontend's /api/inquiries inserts
-- using the service_role key (which bypasses RLS). The anon/public client has
-- no access. Do not add a public insert policy unless you also add rate limiting.
alter table inquiries enable row level security;
