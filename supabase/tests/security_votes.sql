-- Denver Spotlight — voting security tests (LOCAL ONLY).
-- Run:  docker exec -i supabase_db_SPOTLGHTSB psql -U postgres -v ON_ERROR_STOP=1 -q < supabase/tests/security_votes.sql
-- Needs migrations 0001–0011 + supabase/seed.sql (the LOCAL TEST season).
-- Everything runs in one transaction and is ROLLED BACK at the end.
-- Any failed expectation raises and aborts with a non-zero exit code.

begin;

-- ── Fixtures ────────────────────────────────────────────────────────────────
-- Org + seeded season/categories/finalists come from seed.sql.
insert into public.participants (id, org_id, email, email_normalized, email_hash, display_name, email_verified_at)
values
  ('d0000000-0000-4000-8000-000000000001', 'a1b2c3d4-0001-0001-0001-000000000001', 'voter1@test.local', 'voter1@test.local', repeat('a', 64), 'Voter One', now()),
  ('d0000000-0000-4000-8000-000000000002', 'a1b2c3d4-0001-0001-0001-000000000001', 'voter2@test.local', 'voter2@test.local', repeat('b', 64), 'Voter Two', null),
  ('d0000000-0000-4000-8000-000000000003', 'a1b2c3d4-0001-0001-0001-000000000001', 'voter3@test.local', 'voter3@test.local', repeat('c', 64), 'Voter Three', now());
update public.participants set flags = '{blocked}' where id = 'd0000000-0000-4000-8000-000000000003';

-- Staff users: committee + editor.
insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values
  ('e0000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'committee@test.local', '', now(), '{}', '{}', now(), now()),
  ('e0000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'editor@test.local', '', now(), '{}', '{}', now(), now());
update public.profiles set org_id = 'a1b2c3d4-0001-0001-0001-000000000001', role = 'committee' where id = 'e0000000-0000-4000-8000-000000000001';
update public.profiles set org_id = 'a1b2c3d4-0001-0001-0001-000000000001', role = 'editor'    where id = 'e0000000-0000-4000-8000-000000000002';

-- Helper: first two finalists in category 1 and one in category 2.
create temporary table t_ids as
select
  (select id from public.award_finalists where category_id = 'c0000000-0000-4000-8000-000000000001' order by sort_order limit 1) as f1a,
  (select id from public.award_finalists where category_id = 'c0000000-0000-4000-8000-000000000001' order by sort_order offset 1 limit 1) as f1b,
  (select id from public.award_finalists where category_id = 'c0000000-0000-4000-8000-000000000002' order by sort_order limit 1) as f2a;
grant select on t_ids to public;

-- ── 1. anon: no table access; public view works ────────────────────────────
do $$
declare n int;
begin
  set local role anon;
  begin perform 1 from public.award_votes limit 1; raise exception 'FAIL anon read award_votes';
  exception when insufficient_privilege then raise notice 'ok  anon cannot read award_votes'; end;
  begin perform 1 from public.award_ballots limit 1; raise exception 'FAIL anon read award_ballots';
  exception when insufficient_privilege then raise notice 'ok  anon cannot read award_ballots'; end;
  begin perform 1 from public.award_tallies limit 1; raise exception 'FAIL anon read award_tallies';
  exception when insufficient_privilege then raise notice 'ok  anon cannot read award_tallies'; end;
  begin perform 1 from public.award_finalists limit 1; raise exception 'FAIL anon read award_finalists';
  exception when insufficient_privilege then raise notice 'ok  anon cannot read award_finalists table'; end;
  begin perform public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027', '[]'::jsonb, null);
        raise exception 'FAIL anon executed cast_ballot';
  exception when insufficient_privilege then raise notice 'ok  anon cannot execute cast_ballot'; end;
  select count(*) into n from public.public_finalists;
  if n < 1 then raise exception 'FAIL public_finalists empty for anon'; end if;
  raise notice 'ok  anon sees % public finalists', n;
  reset role;
end $$;

-- ── 2. service_role: cast, double vote, bad picks ──────────────────────────
do $$
declare ids record; r jsonb;
begin
  select * into ids from t_ids;
  set local role service_role;

  r := public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027',
         jsonb_build_array(jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000001', 'finalist_id', ids.f1a)), 'iphash1');
  if jsonb_array_length(r->'picks') <> 1 then raise exception 'FAIL cast_ballot result %', r; end if;
  raise notice 'ok  first ballot cast (%)', r->>'ballot_id';

  -- same category again (different finalist) → already_voted, nothing saved
  begin
    perform public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027',
      jsonb_build_array(
        jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000002', 'finalist_id', ids.f2a),
        jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000001', 'finalist_id', ids.f1b)), null);
    raise exception 'FAIL double vote accepted';
  exception when raise_exception then
    if sqlerrm <> 'already_voted' then raise; end if;
    raise notice 'ok  double vote rejected (already_voted)';
  end;
  if (select count(*) from public.award_votes where participant_id = 'd0000000-0000-4000-8000-000000000001') <> 1 then
    raise exception 'FAIL partial ballot was saved';
  end if;
  raise notice 'ok  all-or-nothing: no partial save';

  -- coming back for a different category is allowed
  perform public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027',
    jsonb_build_array(jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000002', 'finalist_id', ids.f2a)), null);
  raise notice 'ok  second ballot for a skipped category accepted';

  -- finalist from another category → invalid_pick
  begin
    perform public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027',
      jsonb_build_array(jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000003', 'finalist_id', ids.f1a)), null);
    raise exception 'FAIL cross-category pick accepted';
  exception when raise_exception then
    if sqlerrm <> 'invalid_pick' then raise; end if;
    raise notice 'ok  cross-category pick rejected (invalid_pick)';
  end;

  -- two picks in one category → invalid_pick
  begin
    perform public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027',
      jsonb_build_array(
        jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000004', 'finalist_id', ids.f1a),
        jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000004', 'finalist_id', ids.f1b)), null);
    raise exception 'FAIL duplicate-category ballot accepted';
  exception when raise_exception then
    if sqlerrm <> 'invalid_pick' then raise; end if;
    raise notice 'ok  duplicate category rejected (invalid_pick)';
  end;

  -- unverified voter
  begin
    perform public.cast_ballot('d0000000-0000-4000-8000-000000000002', 'b0000000-0000-4000-8000-000000002027',
      jsonb_build_array(jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000001', 'finalist_id', ids.f1a)), null);
    raise exception 'FAIL unverified voter accepted';
  exception when raise_exception then
    if sqlerrm <> 'participant_unverified' then raise; end if;
    raise notice 'ok  unverified voter rejected';
  end;

  -- blocked voter
  begin
    perform public.cast_ballot('d0000000-0000-4000-8000-000000000003', 'b0000000-0000-4000-8000-000000002027',
      jsonb_build_array(jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000001', 'finalist_id', ids.f1a)), null);
    raise exception 'FAIL blocked voter accepted';
  exception when raise_exception then
    if sqlerrm <> 'participant_blocked' then raise; end if;
    raise notice 'ok  blocked voter rejected';
  end;

  -- append-only, even for the service role
  begin update public.award_votes set finalist_id = ids.f1b where participant_id = 'd0000000-0000-4000-8000-000000000001';
        raise exception 'FAIL service_role updated a vote';
  exception when insufficient_privilege then raise notice 'ok  votes cannot be updated'; end;
  begin delete from public.award_votes where participant_id = 'd0000000-0000-4000-8000-000000000001';
        raise exception 'FAIL service_role deleted a vote';
  exception when insufficient_privilege then raise notice 'ok  votes cannot be deleted'; end;

  -- audit trail written
  if not exists (select 1 from public.audit_log where action = 'ballot_cast' and actor_id = 'd0000000-0000-4000-8000-000000000001') then
    raise exception 'FAIL no ballot_cast audit row';
  end if;
  raise notice 'ok  ballot_cast written to audit_log';
  reset role;
end $$;

-- Even postgres can't rewrite votes (trigger).
do $$
begin
  begin delete from public.award_votes; raise exception 'FAIL postgres deleted votes';
  exception when insufficient_privilege then raise notice 'ok  append-only trigger blocks postgres too'; end;
end $$;

-- ── 3. staff JWTs: committee sees tallies, editor doesn't ──────────────────
do $$
declare n int; v int;
begin
  set local role authenticated;
  perform set_config('request.jwt.claims', '{"sub":"e0000000-0000-4000-8000-000000000001","role":"authenticated"}', true);
  select count(*), coalesce(sum(votes), 0) into n, v from public.award_tallies where season_id = 'b0000000-0000-4000-8000-000000002027';
  if n = 0 or v <> 2 then raise exception 'FAIL committee tallies rows=% votes=%', n, v; end if;
  raise notice 'ok  committee sees tallies (% finalists, % votes)', n, v;
  select count(*) into n from public.award_votes;
  if n <> 2 then raise exception 'FAIL committee should read 2 votes, got %', n; end if;
  raise notice 'ok  committee reads raw votes';
  begin insert into public.award_votes (org_id, season_id, category_id, finalist_id, participant_id, ballot_id)
        select org_id, season_id, category_id, finalist_id, participant_id, ballot_id from public.award_votes limit 1;
        raise exception 'FAIL committee inserted a vote';
  exception when insufficient_privilege then raise notice 'ok  committee cannot insert votes'; end;

  perform set_config('request.jwt.claims', '{"sub":"e0000000-0000-4000-8000-000000000002","role":"authenticated"}', true);
  select count(*) into n from public.award_tallies;
  if n <> 0 then raise exception 'FAIL editor sees % tally rows', n; end if;
  raise notice 'ok  editor sees no tallies';
  select count(*) into n from public.award_votes;
  if n <> 0 then raise exception 'FAIL editor reads % votes', n; end if;
  raise notice 'ok  editor reads no votes';
  select count(*) into n from public.award_finalists;
  if n = 0 then raise exception 'FAIL editor cannot read finalists'; end if;
  raise notice 'ok  editor reads finalists (%)', n;
  reset role;
end $$;

-- ── 4. closed season ────────────────────────────────────────────────────────
update public.seasons set status = 'closed' where id = 'b0000000-0000-4000-8000-000000002027';
do $$
declare ids record; n int;
begin
  select * into ids from t_ids;
  set local role service_role;
  begin
    perform public.cast_ballot('d0000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000002027',
      jsonb_build_array(jsonb_build_object('category_id', 'c0000000-0000-4000-8000-000000000003',
        'finalist_id', (select id from public.award_finalists where category_id = 'c0000000-0000-4000-8000-000000000003' limit 1))), null);
    raise exception 'FAIL vote accepted in closed season';
  exception when raise_exception then
    if sqlerrm <> 'voting_closed' then raise; end if;
    raise notice 'ok  closed season rejects votes (voting_closed)';
  end;
  reset role;
  set local role anon;
  select count(*) into n from public.public_finalists;
  if n <> 0 then raise exception 'FAIL public_finalists visible after close (%)', n; end if;
  raise notice 'ok  public_finalists hidden once voting closes';
  reset role;
end $$;

-- ── 5. staff_reset is a valid verification purpose ─────────────────────────
do $$
begin
  set local role service_role;
  insert into public.verification_codes (org_id, channel, target_hash, purpose, code_hash, expires_at)
  values ('a1b2c3d4-0001-0001-0001-000000000001', 'email', repeat('d', 64), 'staff_reset', repeat('e', 64), now() + interval '10 minutes');
  raise notice 'ok  staff_reset verification code accepted';
  reset role;
end $$;

\echo 'ALL VOTING SECURITY TESTS PASSED'
rollback;
