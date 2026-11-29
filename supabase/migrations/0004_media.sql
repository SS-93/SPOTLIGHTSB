-- Denver Spotlight — Migration 0004
-- media_assets table + Supabase Storage buckets and org-scoped storage policies.
-- Depends on: 0003_orgs_and_profiles.sql
-- Idempotent: safe to re-run.
-- Applied: NOT APPLIED (written 2026-09-02, security-hardened 2026-11-15 — S2).
--
-- S2 FIX (AGENTS.awards.md §5): the original storage policies let ANY signed-in
-- user read/write every object in media-private, across orgs. Now:
--   * Object key convention (ALL buckets): {org_id}/{...}
--       media-public / media-private : {org_id}/{yyyy}/{mm}/{uuid}.{ext}
--       nominee-uploads              : {org_id}/{season_id}/{participant_id}/{uuid}.{ext}
--     (org_id — a uuid — replaces the old org_slug prefix: it never changes and
--      lets policies compare against public.current_org_id() directly.)
--   * Every storage.objects policy checks
--       (storage.foldername(name))[1] = public.current_org_id()::text  + role.
--   * owner/editor/media may write media-public/media-private; media may only
--     insert and update THEIR OWN uploads; only owner/editor may delete.
--   * media-public is world-readable; writes still org + role scoped.
--   * nominee-uploads (candidate work samples) is written ONLY by the server
--     with the service role (no insert/update/delete policy for any JWT role).
--   * Per-bucket file_size_limit + allowed_mime_types.

-- ── media_assets ────────────────────────────────────────────────────────────
create table if not exists public.media_assets (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations(id),
  storage_path  text not null,   -- full object key, e.g. {org_id}/2026/09/{uuid}.mp4
  bucket        text not null default 'media-public',
  kind          text not null check (kind in ('image', 'video', 'qr')),
  mime          text,
  bytes         bigint,
  width         int,
  height        int,
  duration_s    numeric,
  alt_text      text,
  caption       text,
  credit        text,
  tags          text[],
  uploaded_by   uuid references public.profiles(id) on delete set null,
  created_at    timestamptz not null default now()
);

alter table public.media_assets drop constraint if exists media_assets_bucket_check;
alter table public.media_assets add constraint media_assets_bucket_check
  check (bucket in ('media-public', 'media-private'));
-- Path must live under the row's org prefix (mirrors the storage policies).
alter table public.media_assets drop constraint if exists media_assets_path_org_prefix;
alter table public.media_assets add constraint media_assets_path_org_prefix
  check (split_part(storage_path, '/', 1) = org_id::text and position('..' in storage_path) = 0);

alter table public.media_assets enable row level security;

-- All staff of the org may browse the library.
drop policy if exists media_assets_org_read on public.media_assets;
create policy media_assets_org_read on public.media_assets
  for select to authenticated
  using (org_id = (select public.current_org_id()));

drop policy if exists media_assets_org_write on public.media_assets;
create policy media_assets_org_write on public.media_assets
  for insert to authenticated
  with check (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) in ('owner', 'editor', 'media')
    and uploaded_by = (select auth.uid())
  );

-- owner/editor edit anything in the org; media only their own uploads (tagging).
drop policy if exists media_assets_org_update on public.media_assets;
create policy media_assets_org_update on public.media_assets
  for update to authenticated
  using (
    org_id = (select public.current_org_id())
    and (
      (select public.current_role_name()) in ('owner', 'editor')
      or ((select public.current_role_name()) = 'media' and uploaded_by = (select auth.uid()))
    )
  )
  with check (
    org_id = (select public.current_org_id())
    and (
      (select public.current_role_name()) in ('owner', 'editor')
      or ((select public.current_role_name()) = 'media' and uploaded_by = (select auth.uid()))
    )
  );

drop policy if exists media_assets_org_delete on public.media_assets;
create policy media_assets_org_delete on public.media_assets
  for delete to authenticated
  using (
    org_id = (select public.current_org_id())
    and (select public.current_role_name()) in ('owner', 'editor')
  );

revoke all on public.media_assets from anon;

create index if not exists media_assets_org_created_idx on public.media_assets (org_id, created_at desc);
create index if not exists media_assets_org_kind_idx on public.media_assets (org_id, kind);
create index if not exists media_assets_tags_idx on public.media_assets using gin (tags);
create index if not exists media_assets_uploaded_by_idx on public.media_assets (uploaded_by);

-- ── Storage buckets ─────────────────────────────────────────────────────────
-- media-public : published, CDN-served. Images + short promo video. 50 MB cap
--                (promo clips are 5–11 MB). The server sign route additionally
--                caps images at 15 MB (bucket limits are per bucket, not per MIME).
-- media-private: drafts / unapproved. Images (15 MB, route-enforced) + video
--                up to 200 MB (bucket cap).
-- nominee-uploads: candidate work-sample images, server-written only. 10 MB.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('media-public',    'media-public',    true,  52428800,
     array['image/jpeg','image/png','image/webp','image/avif','video/mp4','video/quicktime']),
  ('media-private',   'media-private',   false, 209715200,
     array['image/jpeg','image/png','image/webp','image/avif','video/mp4','video/quicktime']),
  ('nominee-uploads', 'nominee-uploads', false, 10485760,
     array['image/jpeg','image/png','image/webp','image/avif'])
on conflict (id) do update
  set public             = excluded.public,
      file_size_limit    = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- ── Storage policies ────────────────────────────────────────────────────────
-- Remove the insecure originals.
drop policy if exists media_public_anon_read    on storage.objects;
drop policy if exists media_public_auth_upload  on storage.objects;
drop policy if exists media_private_auth_only   on storage.objects;

-- media-public: world-readable.
drop policy if exists media_public_read on storage.objects;
create policy media_public_read on storage.objects
  for select to anon, authenticated
  using (bucket_id = 'media-public');

-- Staff read of private media in their own org. media role: own uploads only.
drop policy if exists media_private_staff_read on storage.objects;
create policy media_private_staff_read on storage.objects
  for select to authenticated
  using (
    bucket_id = 'media-private'
    and (storage.foldername(name))[1] = (select public.current_org_id())::text
    and (
      (select public.current_role_name()) in ('owner', 'editor')
      or ((select public.current_role_name()) = 'media' and owner_id = (select auth.uid())::text)
    )
  );

drop policy if exists media_staff_insert on storage.objects;
create policy media_staff_insert on storage.objects
  for insert to authenticated
  with check (
    bucket_id in ('media-public', 'media-private')
    and (storage.foldername(name))[1] = (select public.current_org_id())::text
    and (select public.current_role_name()) in ('owner', 'editor', 'media')
  );

drop policy if exists media_staff_update on storage.objects;
create policy media_staff_update on storage.objects
  for update to authenticated
  using (
    bucket_id in ('media-public', 'media-private')
    and (storage.foldername(name))[1] = (select public.current_org_id())::text
    and (
      (select public.current_role_name()) in ('owner', 'editor')
      or ((select public.current_role_name()) = 'media' and owner_id = (select auth.uid())::text)
    )
  )
  with check (
    bucket_id in ('media-public', 'media-private')
    and (storage.foldername(name))[1] = (select public.current_org_id())::text
    and (
      (select public.current_role_name()) in ('owner', 'editor')
      or ((select public.current_role_name()) = 'media' and owner_id = (select auth.uid())::text)
    )
  );

drop policy if exists media_staff_delete on storage.objects;
create policy media_staff_delete on storage.objects
  for delete to authenticated
  using (
    bucket_id in ('media-public', 'media-private')
    and (storage.foldername(name))[1] = (select public.current_org_id())::text
    and (select public.current_role_name()) in ('owner', 'editor')
  );

-- nominee-uploads: staff who review nominations may read (signed URLs are the
-- normal path). NO insert/update/delete policies → only service_role writes.
drop policy if exists nominee_uploads_staff_read on storage.objects;
create policy nominee_uploads_staff_read on storage.objects
  for select to authenticated
  using (
    bucket_id = 'nominee-uploads'
    and (storage.foldername(name))[1] = (select public.current_org_id())::text
    and (select public.current_role_name()) in ('owner', 'committee', 'editor')
  );
