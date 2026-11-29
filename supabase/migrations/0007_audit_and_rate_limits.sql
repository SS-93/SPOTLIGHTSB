-- Denver Spotlight — Migration 0007
-- Append-only audit log + fixed-window rate limiter.
-- Depends on: 0003 (organizations, profiles, helpers)
-- Idempotent: safe to re-run.
-- Applied: NOT APPLIED (written 2026-11-15, Phase 0.B).

-- ── audit_log ───────────────────────────────────────────────────────────────
-- Append-only for EVERYONE (including owners and the service role): enforced by
-- a trigger, not just RLS, so a buggy server action can't rewrite history.
-- Writers: SECURITY INVOKER RPCs running as service_role, public.write_audit(),
-- and the profiles role/org audit trigger below.
create table if not exists public.audit_log (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid references public.organizations(id) on delete set null,
  actor_type  text not null check (actor_type in ('staff', 'participant', 'system')),
  actor_id    uuid,                       -- profiles.id (staff) | participants.id | null
  action      text not null,              -- e.g. nomination.submitted, staff.role_changed
  entity      text not null,              -- table / aggregate name
  entity_id   uuid,
  before      jsonb,
  after       jsonb,
  ip_hash     text,                       -- HMAC(IP_HASH_SECRET, ip) — never raw
  created_at  timestamptz not null default now()
);

alter table public.audit_log enable row level security;

create index if not exists audit_log_org_created_idx on public.audit_log (org_id, created_at desc);
create index if not exists audit_log_entity_idx on public.audit_log (entity, entity_id);
create index if not exists audit_log_actor_idx on public.audit_log (actor_id);

drop policy if exists audit_log_staff_read on public.audit_log;
create policy audit_log_staff_read on public.audit_log
  for select to authenticated
  using (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) in ('owner', 'committee')
  );
-- No insert/update/delete policies for JWT roles.

create or replace function public.audit_log_block_mutation()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  raise exception 'audit_log_append_only' using errcode = '42501';
end;
$$;

drop trigger if exists audit_log_no_update_delete on public.audit_log;
create trigger audit_log_no_update_delete
  before update or delete on public.audit_log
  for each row execute function public.audit_log_block_mutation();

drop trigger if exists audit_log_no_truncate on public.audit_log;
create trigger audit_log_no_truncate
  before truncate on public.audit_log
  for each statement execute function public.audit_log_block_mutation();

revoke all on public.audit_log from anon;
revoke insert, update, delete, truncate on public.audit_log from authenticated;
revoke update, delete, truncate on public.audit_log from service_role;
grant select, insert on public.audit_log to service_role;

-- Helper used by RPCs (and callable by the server for ad-hoc events).
create or replace function public.write_audit(
  p_org        uuid,
  p_actor_type text,
  p_actor_id   uuid,
  p_action     text,
  p_entity     text,
  p_entity_id  uuid,
  p_before     jsonb default null,
  p_after      jsonb default null,
  p_ip_hash    text  default null
) returns uuid
language sql
security invoker
set search_path = public, pg_temp
as $$
  insert into public.audit_log (org_id, actor_type, actor_id, action, entity, entity_id, before, after, ip_hash)
  values (p_org, p_actor_type, p_actor_id, p_action, p_entity, p_entity_id, p_before, p_after, p_ip_hash)
  returning id
$$;

revoke all on function public.write_audit(uuid, text, uuid, text, text, uuid, jsonb, jsonb, text)
  from public, anon, authenticated;
grant execute on function public.write_audit(uuid, text, uuid, text, text, uuid, jsonb, jsonb, text)
  to service_role;

-- ── Audit staff role / org changes (invite acceptance, owner edits) ─────────
create or replace function public.profiles_audit_privileged_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.role is distinct from old.role or new.org_id is distinct from old.org_id then
    insert into public.audit_log (org_id, actor_type, actor_id, action, entity, entity_id, before, after)
    values (
      coalesce(new.org_id, old.org_id),
      case when auth.uid() is null then 'system' else 'staff' end,
      auth.uid(),
      'staff.role_changed',
      'profiles',
      new.id,
      jsonb_build_object('role', old.role, 'org_id', old.org_id),
      jsonb_build_object('role', new.role, 'org_id', new.org_id)
    );
  end if;
  return new;
end;
$$;

revoke all on function public.profiles_audit_privileged_change() from public, anon, authenticated;

drop trigger if exists profiles_audit_privileged_change on public.profiles;
create trigger profiles_audit_privileged_change
  after update on public.profiles
  for each row execute function public.profiles_audit_privileged_change();

-- ── rate_limits ─────────────────────────────────────────────────────────────
-- Fixed-window counters. Keys are opaque strings built by the server, e.g.
--   'verify:email:<target_hash>', 'nominate:ip:<ip_hash>', 'inquiry:ip:<ip_hash>'
-- (never raw emails / IPs).
create table if not exists public.rate_limits (
  key          text        not null,
  window_start timestamptz not null,
  hits         int         not null default 0,
  primary key (key, window_start)
);

alter table public.rate_limits enable row level security;
-- No policies: service_role only.
revoke all on public.rate_limits from anon, authenticated;
grant select, insert, update, delete on public.rate_limits to service_role;

create index if not exists rate_limits_window_idx on public.rate_limits (window_start);

-- Atomically counts one hit for p_key in the current fixed window and returns
-- TRUE if the request is allowed (hits <= p_max), FALSE if over the limit.
create or replace function public.hit_rate_limit(p_key text, p_window_seconds int, p_max int)
returns boolean
language plpgsql
security invoker
set search_path = public, pg_temp
as $$
declare
  v_window timestamptz;
  v_hits   int;
begin
  if p_key is null or p_window_seconds is null or p_window_seconds <= 0 or p_max is null or p_max < 0 then
    raise exception 'invalid_rate_limit_args' using errcode = '22023';
  end if;

  v_window := to_timestamp(floor(extract(epoch from now()) / p_window_seconds) * p_window_seconds);

  insert into public.rate_limits as rl (key, window_start, hits)
  values (p_key, v_window, 1)
  on conflict (key, window_start) do update set hits = rl.hits + 1
  returning hits into v_hits;

  return v_hits <= p_max;
end;
$$;

revoke all on function public.hit_rate_limit(text, int, int) from public, anon, authenticated;
grant execute on function public.hit_rate_limit(text, int, int) to service_role;

-- CLEANUP NOTE: rows are tiny but accumulate. Prune periodically, e.g. daily
-- from a server cron / Vercel cron, or with pg_cron if enabled:
--   select cron.schedule('prune-rate-limits', '17 4 * * *',
--     $$ select public.prune_rate_limits(interval '2 days') $$);
create or replace function public.prune_rate_limits(p_older_than interval default interval '2 days')
returns int
language sql
security invoker
set search_path = public, pg_temp
as $$
  with d as (
    delete from public.rate_limits where window_start < now() - p_older_than returning 1
  )
  select count(*)::int from d
$$;

revoke all on function public.prune_rate_limits(interval) from public, anon, authenticated;
grant execute on function public.prune_rate_limits(interval) to service_role;

-- ── Grants hygiene for pre-existing PII tables ──────────────────────────────
-- 0001 (applied) and 0002 can't be edited; tighten here. The service-role
-- insert from /api/inquiries is unaffected.
revoke all on public.inquiries from anon, authenticated;
do $$ begin
  if to_regclass('public.passport_entries') is not null then
    execute 'revoke all on public.passport_entries from anon, authenticated';
  end if;
end $$;
