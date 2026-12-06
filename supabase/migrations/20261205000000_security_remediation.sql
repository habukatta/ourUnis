-- ============================================================================
-- ourUnis Security Remediation Migration
-- Version: 20261205000000
--
-- Remediates:
--   1. Unauthorized connection inserts & missing consent workflow
--   2. Broad authenticated profile/friend_code/email enumeration
--   3. Peer private_colleges exposure (including notes & requirements)
--   4. Missing accepted-connection checks in shared_colleges / progress / votes
--   5. Group ownership takeover & missing membership checks on removed members
--   6. Exposed get_email_for_username RPC, unsafe handle_new_user fallback,
--      and unconstrained is_group_member execution/probing
--   7. Mutable ownership, identity, and parent-reference columns on updates
--
-- NOTE: Review carefully before executing against Supabase. Do NOT assume
--       execution without verifying with multi-account tests.
-- ============================================================================

BEGIN;

-- ============================================================================
-- 1. SCHEMA & DATA CLEANUP (profiles & connections)
-- ============================================================================

-- 1a. Ensure profiles.share_my_colleges exists, backfill NULLs to FALSE, and
-- enforce NOT NULL DEFAULT FALSE so Swift's non-optional Bool never fails.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'profiles'
      AND column_name = 'share_my_colleges'
  ) THEN
    ALTER TABLE public.profiles
      ADD COLUMN share_my_colleges BOOLEAN NOT NULL DEFAULT FALSE;
  ELSE
    UPDATE public.profiles
    SET share_my_colleges = FALSE
    WHERE share_my_colleges IS NULL;

    ALTER TABLE public.profiles
      ALTER COLUMN share_my_colleges SET DEFAULT FALSE,
      ALTER COLUMN share_my_colleges SET NOT NULL;
  END IF;
END $$;

-- 1b. Scrub any email addresses previously copied into profiles.display_name
-- by the old handle_new_user() trigger fallback.
UPDATE public.profiles
SET display_name = COALESCE(
  NULLIF(trim(username), ''),
  'ourUnis User'
)
WHERE display_name IS NOT NULL
  AND display_name LIKE '%@%';

-- 1c. Add connection consent columns (`status`, `requested_by`) and safely
-- normalize existing connection rows BEFORE adding canonical CHECK / UNIQUE
-- constraints. Drops any existing immutable-column triggers first so this
-- migration remains safe and idempotent on re-runs.
DROP TRIGGER IF EXISTS trg_lock_connections_immutable_columns ON public.connections;
DROP TRIGGER IF EXISTS trg_lock_shared_colleges_immutable_columns ON public.shared_colleges;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'connections'
      AND column_name = 'status'
  ) THEN
    ALTER TABLE public.connections ADD COLUMN status TEXT;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'connections'
      AND column_name = 'requested_by'
  ) THEN
    ALTER TABLE public.connections
      ADD COLUMN requested_by UUID REFERENCES public.profiles(id) ON DELETE SET NULL;
  END IF;
END $$;

-- Normalize existing status text and backfill NULLs to 'accepted'.
-- Abort explicitly if any unknown status exists so nothing is silently altered.
DO $$
DECLARE
  bad_status_count INTEGER;
BEGIN
  UPDATE public.connections
  SET status = lower(trim(status))
  WHERE status IS NOT NULL
    AND status <> lower(trim(status));

  SELECT COUNT(*) INTO bad_status_count
  FROM public.connections
  WHERE status IS NOT NULL
    AND status NOT IN ('pending', 'accepted');

  IF bad_status_count > 0 THEN
    RAISE EXCEPTION
      'MIGRATION_ABORTED: Found % connection row(s) with unrecognized status outside (''pending'', ''accepted''). Inspect public.connections before migrating.',
      bad_status_count;
  END IF;

  UPDATE public.connections
  SET status = 'accepted'
  WHERE status IS NULL;
END $$;

-- Preserve any anomalous rows (self-connections or merged duplicate pairs) in an
-- internal, client-inaccessible archive table instead of silently discarding them.
CREATE TABLE IF NOT EXISTS public._migration_connection_archive (
  archive_id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  archive_reason TEXT NOT NULL,
  original_connection_id UUID NOT NULL,
  user1_id UUID NOT NULL,
  user2_id UUID NOT NULL,
  status TEXT,
  requested_by UUID,
  original_created_at TIMESTAMP WITH TIME ZONE,
  merged_into_connection_id UUID,
  dependent_shared_data JSONB,
  archived_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);

ALTER TABLE public._migration_connection_archive ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public._migration_connection_archive FROM PUBLIC, anon, authenticated;

-- Handle self-connections (user1_id = user2_id), duplicate pairs
-- (e.g. both (A,B) and (B,A)), and reversed pairs (user1_id > user2_id).
DO $$
DECLARE
  self_rec RECORD;
  self_count INTEGER := 0;
  dup_group RECORD;
  dup_row RECORD;
  winner_row public.connections%ROWTYPE;
  merged_status TEXT;
  merged_requested_by UUID;
  moved_rows INTEGER := 0;
  merged_dup_count INTEGER := 0;
  repointed_sc_count INTEGER := 0;
  swapped_count INTEGER := 0;
  invalid_pending_count INTEGER := 0;
  invalid_requester_count INTEGER := 0;
  dependent_snapshot JSONB;
BEGIN
  -- Step 1: Archive and remove self-connections (cannot satisfy user1_id < user2_id).
  -- Any dependent shared_colleges/progress/votes are captured as JSONB before removal.
  FOR self_rec IN
    SELECT *
    FROM public.connections
    WHERE user1_id = user2_id
    ORDER BY created_at ASC NULLS LAST, id ASC
  LOOP
    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'shared_college', to_jsonb(sc),
          'progress', COALESCE((
            SELECT jsonb_agg(to_jsonb(scp))
            FROM public.shared_college_progress scp
            WHERE scp.shared_college_id = sc.id
          ), '[]'::jsonb),
          'votes', COALESCE((
            SELECT jsonb_agg(to_jsonb(v))
            FROM public.votes v
            WHERE v.shared_college_id = sc.id
          ), '[]'::jsonb)
        )
      ),
      '[]'::jsonb
    )
    INTO dependent_snapshot
    FROM public.shared_colleges sc
    WHERE sc.connection_id = self_rec.id;

    INSERT INTO public._migration_connection_archive (
      archive_reason,
      original_connection_id,
      user1_id,
      user2_id,
      status,
      requested_by,
      original_created_at,
      merged_into_connection_id,
      dependent_shared_data
    ) VALUES (
      'self_connection_removed',
      self_rec.id,
      self_rec.user1_id,
      self_rec.user2_id,
      self_rec.status,
      self_rec.requested_by,
      self_rec.created_at,
      NULL,
      dependent_snapshot
    );

    DELETE FROM public.connections WHERE id = self_rec.id;
    self_count := self_count + 1;
  END LOOP;

  IF self_count > 0 THEN
    RAISE NOTICE 'Archived and removed % self-connection row(s) into public._migration_connection_archive.', self_count;
  END IF;

  -- Step 2: Merge duplicate unordered pairs (e.g. (A,B) and (B,A)) into one
  -- canonical winner row, re-pointing all shared_colleges.connection_id FKs so
  -- no shared_colleges, shared_college_progress, or votes are cascade-deleted.
  FOR dup_group IN
    SELECT
      LEAST(user1_id, user2_id) AS pair_u1,
      GREATEST(user1_id, user2_id) AS pair_u2
    FROM public.connections
    GROUP BY LEAST(user1_id, user2_id), GREATEST(user1_id, user2_id)
    HAVING COUNT(*) > 1
  LOOP
    SELECT *
    INTO winner_row
    FROM public.connections c
    WHERE LEAST(c.user1_id, c.user2_id) = dup_group.pair_u1
      AND GREATEST(c.user1_id, c.user2_id) = dup_group.pair_u2
    ORDER BY
      CASE WHEN c.status = 'accepted' THEN 0 ELSE 1 END,
      CASE WHEN c.user1_id < c.user2_id THEN 0 ELSE 1 END,
      c.created_at ASC NULLS LAST,
      c.id::text ASC
    LIMIT 1;

    SELECT CASE
      WHEN EXISTS (
        SELECT 1
        FROM public.connections c
        WHERE LEAST(c.user1_id, c.user2_id) = dup_group.pair_u1
          AND GREATEST(c.user1_id, c.user2_id) = dup_group.pair_u2
          AND c.status = 'accepted'
      ) THEN 'accepted'
      ELSE 'pending'
    END INTO merged_status;

    SELECT c.requested_by
    INTO merged_requested_by
    FROM public.connections c
    WHERE LEAST(c.user1_id, c.user2_id) = dup_group.pair_u1
      AND GREATEST(c.user1_id, c.user2_id) = dup_group.pair_u2
      AND c.requested_by IS NOT NULL
      AND c.requested_by IN (dup_group.pair_u1, dup_group.pair_u2)
    ORDER BY
      CASE WHEN c.id = winner_row.id THEN 0 ELSE 1 END,
      c.created_at ASC NULLS LAST,
      c.id::text ASC
    LIMIT 1;

    FOR dup_row IN
      SELECT *
      FROM public.connections c
      WHERE LEAST(c.user1_id, c.user2_id) = dup_group.pair_u1
        AND GREATEST(c.user1_id, c.user2_id) = dup_group.pair_u2
        AND c.id <> winner_row.id
    LOOP
      UPDATE public.shared_colleges
      SET connection_id = winner_row.id
      WHERE connection_id = dup_row.id;

      GET DIAGNOSTICS moved_rows = ROW_COUNT;
      repointed_sc_count := repointed_sc_count + moved_rows;

      INSERT INTO public._migration_connection_archive (
        archive_reason,
        original_connection_id,
        user1_id,
        user2_id,
        status,
        requested_by,
        original_created_at,
        merged_into_connection_id,
        dependent_shared_data
      ) VALUES (
        'duplicate_pair_merged',
        dup_row.id,
        dup_row.user1_id,
        dup_row.user2_id,
        dup_row.status,
        dup_row.requested_by,
        dup_row.created_at,
        winner_row.id,
        NULL
      );

      DELETE FROM public.connections WHERE id = dup_row.id;
      merged_dup_count := merged_dup_count + 1;
    END LOOP;

    UPDATE public.connections
    SET status = merged_status,
        requested_by = COALESCE(requested_by, merged_requested_by)
    WHERE id = winner_row.id;
  END LOOP;

  IF merged_dup_count > 0 THEN
    RAISE NOTICE 'Merged % duplicate connection row(s) into canonical pairs (re-pointed % shared_colleges row(s); archived in public._migration_connection_archive).', merged_dup_count, repointed_sc_count;
  END IF;

  -- Step 3: Canonicalize any reversed pairs (user1_id > user2_id) in place,
  -- preserving id, created_at, status, requested_by, and all foreign keys.
  UPDATE public.connections
  SET user1_id = LEAST(user1_id, user2_id),
      user2_id = GREATEST(user1_id, user2_id)
  WHERE user1_id > user2_id;

  GET DIAGNOSTICS swapped_count = ROW_COUNT;
  IF swapped_count > 0 THEN
    RAISE NOTICE 'Canonicalized % reversed connection pair(s) to (user1_id < user2_id).', swapped_count;
  END IF;

  -- Step 4: Verify remaining row invariants before adding CHECK constraints.
  SELECT COUNT(*) INTO invalid_pending_count
  FROM public.connections
  WHERE status = 'pending' AND requested_by IS NULL;

  IF invalid_pending_count > 0 THEN
    RAISE EXCEPTION
      'MIGRATION_ABORTED: Found % pending connection row(s) with NULL requested_by. Cannot safely infer requester consent.',
      invalid_pending_count;
  END IF;

  SELECT COUNT(*) INTO invalid_requester_count
  FROM public.connections
  WHERE requested_by IS NOT NULL
    AND requested_by <> user1_id
    AND requested_by <> user2_id;

  IF invalid_requester_count > 0 THEN
    RAISE EXCEPTION
      'MIGRATION_ABORTED: Found % connection row(s) where requested_by is neither user1_id nor user2_id.',
      invalid_requester_count;
  END IF;
END $$;

ALTER TABLE public.connections
  ALTER COLUMN status SET DEFAULT 'pending',
  ALTER COLUMN status SET NOT NULL;

-- Enforce valid connection statuses, pending requester recording, and canonical ordering.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'connections_status_check'
      AND conrelid = 'public.connections'::regclass
  ) THEN
    ALTER TABLE public.connections
      ADD CONSTRAINT connections_status_check
      CHECK (status IN ('pending', 'accepted'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'connections_pending_requires_requester'
      AND conrelid = 'public.connections'::regclass
  ) THEN
    ALTER TABLE public.connections
      ADD CONSTRAINT connections_pending_requires_requester
      CHECK (status = 'accepted' OR requested_by IS NOT NULL);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'connections_requester_is_member'
      AND conrelid = 'public.connections'::regclass
  ) THEN
    ALTER TABLE public.connections
      ADD CONSTRAINT connections_requester_is_member
      CHECK (requested_by IS NULL OR requested_by = user1_id OR requested_by = user2_id);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'connections_distinct_users_check'
      AND conrelid = 'public.connections'::regclass
  ) THEN
    ALTER TABLE public.connections
      ADD CONSTRAINT connections_distinct_users_check
      CHECK (user1_id < user2_id);
  END IF;
END $$;

-- Guarantee normalized pair uniqueness even if an older live database drifted.
CREATE UNIQUE INDEX IF NOT EXISTS idx_connections_normalized_pair
  ON public.connections (LEAST(user1_id, user2_id), GREATEST(user1_id, user2_id));

-- 1d. Detect case-insensitive duplicates on profiles.username and groups.join_code
-- before creating the fresh-install-parity unique indexes. Abort with a clear
-- diagnostic if any duplicates exist; never silently modify or delete records.
DO $$
DECLARE
  dup_username_groups INTEGER := 0;
  dup_username_rows INTEGER := 0;
  dup_join_code_groups INTEGER := 0;
  dup_join_code_rows INTEGER := 0;
BEGIN
  SELECT COUNT(*), COALESCE(SUM(cnt), 0)
  INTO dup_username_groups, dup_username_rows
  FROM (
    SELECT lower(username) AS norm_username, COUNT(*) AS cnt
    FROM public.profiles
    WHERE username IS NOT NULL
    GROUP BY lower(username)
    HAVING COUNT(*) > 1
  ) u;

  IF dup_username_groups > 0 THEN
    RAISE EXCEPTION
      'MIGRATION_ABORTED: Found % case-insensitive duplicate username group(s) affecting % row(s) in public.profiles. Resolve duplicate lower(username) values before creating idx_profiles_username_lower.',
      dup_username_groups, dup_username_rows;
  END IF;

  SELECT COUNT(*), COALESCE(SUM(cnt), 0)
  INTO dup_join_code_groups, dup_join_code_rows
  FROM (
    SELECT lower(join_code) AS norm_join_code, COUNT(*) AS cnt
    FROM public.groups
    GROUP BY lower(join_code)
    HAVING COUNT(*) > 1
  ) g;

  IF dup_join_code_groups > 0 THEN
    RAISE EXCEPTION
      'MIGRATION_ABORTED: Found % case-insensitive duplicate join_code group(s) affecting % row(s) in public.groups. Resolve duplicate lower(join_code) values before creating idx_groups_join_code_lower.',
      dup_join_code_groups, dup_join_code_rows;
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_profiles_username_lower
  ON public.profiles (lower(username))
  WHERE username IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_groups_join_code_lower
  ON public.groups (lower(join_code));

-- ============================================================================
-- 2. AUTH & HELPER FUNCTIONS (SECURITY DEFINER HARDENING)
-- ============================================================================

-- 2a. Remove unused get_email_for_username() RPC so anon/authenticated clients
-- cannot enumerate account emails by username. Guard REVOKE so reruns succeed
-- cleanly after the function has already been dropped.
DO $$
BEGIN
  IF to_regprocedure('public.get_email_for_username(text)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.get_email_for_username(TEXT) FROM PUBLIC, anon, authenticated;
    DROP FUNCTION IF EXISTS public.get_email_for_username(TEXT);
  END IF;
END $$;

-- 2b. Harden check_username_available(): ignore empty strings and allow an
-- authenticated user to re-save case variations of their own existing username.
CREATE OR REPLACE FUNCTION public.check_username_available(check_username TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  normalized TEXT;
BEGIN
  normalized := lower(trim(COALESCE(check_username, '')));
  IF normalized = '' THEN
    RETURN FALSE;
  END IF;

  RETURN NOT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE lower(p.username) = normalized
      AND (auth.uid() IS NULL OR p.id <> auth.uid())
  );
END;
$$;

REVOKE ALL ON FUNCTION public.check_username_available(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_username_available(TEXT) TO anon, authenticated;

-- 2c. Harden handle_new_user(): explicit search_path and neutral display_name
-- fallback (never store new.email in profiles.display_name).
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  extracted_username TEXT;
  extracted_display_name TEXT;
BEGIN
  extracted_username := NULLIF(trim(COALESCE(new.raw_user_meta_data->>'username', '')), '');
  extracted_display_name := NULLIF(trim(COALESCE(new.raw_user_meta_data->>'display_name', '')), '');

  -- Never persist email-shaped values into display_name.
  IF extracted_display_name IS NOT NULL AND extracted_display_name LIKE '%@%' THEN
    extracted_display_name := NULL;
  END IF;

  INSERT INTO public.profiles (id, username, display_name)
  VALUES (
    new.id,
    extracted_username,
    COALESCE(extracted_username, extracted_display_name, 'ourUnis User')
  );
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;

-- 2d. Harden is_group_member(): revoke PUBLIC/anon execution and prevent
-- authenticated non-members from probing arbitrary users' group membership.
-- Legitimate RLS checks where the caller checks their own membership or checks
-- another user within a group the caller belongs to remain supported.
CREATE OR REPLACE FUNCTION public.is_group_member(_group_id UUID, _user_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
  SELECT
    auth.uid() IS NOT NULL
    AND (
      _user_id = auth.uid()
      OR EXISTS (
        SELECT 1
        FROM public.group_members gm_caller
        WHERE gm_caller.group_id = _group_id
          AND gm_caller.user_id = auth.uid()
      )
    )
    AND EXISTS (
      SELECT 1
      FROM public.group_members gm_target
      WHERE gm_target.group_id = _group_id
        AND gm_target.user_id = _user_id
    );
$$;

REVOKE ALL ON FUNCTION public.is_group_member(UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_group_member(UUID, UUID) TO authenticated;

-- 2e. Synchronize and harden join_group_by_code().
CREATE OR REPLACE FUNCTION public.join_group_by_code(code_input TEXT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  target_group_id UUID;
  caller_id UUID;
  normalized_code TEXT;
BEGIN
  caller_id := auth.uid();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  normalized_code := lower(trim(COALESCE(code_input, '')));
  IF normalized_code = '' THEN
    RAISE EXCEPTION 'Group with code % not found', code_input;
  END IF;

  SELECT id INTO target_group_id
  FROM public.groups
  WHERE lower(trim(join_code)) = normalized_code
  LIMIT 1;

  IF target_group_id IS NULL THEN
    RAISE EXCEPTION 'Group with code % not found', code_input;
  END IF;

  INSERT INTO public.group_members (group_id, user_id, role)
  VALUES (target_group_id, caller_id, 'member')
  ON CONFLICT (group_id, user_id) DO NOTHING;

  RETURN target_group_id;
END;
$$;

REVOKE ALL ON FUNCTION public.join_group_by_code(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_group_by_code(TEXT) TO authenticated;

-- 2f. Synchronize and harden handle_new_group() function and trigger.
CREATE OR REPLACE FUNCTION public.handle_new_group()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.group_members (group_id, user_id, role)
  VALUES (new.id, new.created_by, 'owner')
  ON CONFLICT (group_id, user_id) DO NOTHING;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION public.handle_new_group() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS on_group_created ON public.groups;
CREATE TRIGGER on_group_created
  AFTER INSERT ON public.groups
  FOR EACH ROW EXECUTE PROCEDURE public.handle_new_group();

-- ============================================================================
-- 3. NEW SCOPED RPCs (Connection Request, Peer Profiles, Friend Colleges)
-- ============================================================================

-- 3a. Secure connection request / reciprocal acceptance by friend code.
-- Direct INSERT on public.connections is revoked; clients must invoke this RPC.
CREATE OR REPLACE FUNCTION public.request_connection_by_friend_code(code_input TEXT)
RETURNS TABLE (
  id UUID,
  user1_id UUID,
  user2_id UUID,
  status TEXT,
  requested_by UUID,
  created_at TIMESTAMP WITH TIME ZONE
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  caller_id UUID;
  normalized_code TEXT;
  target_id UUID;
  u1 UUID;
  u2 UUID;
  existing_row public.connections%ROWTYPE;
BEGIN
  caller_id := auth.uid();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;

  normalized_code := lower(trim(COALESCE(code_input, '')));
  IF normalized_code = '' THEN
    RAISE EXCEPTION 'INVALID_FRIEND_CODE' USING ERRCODE = 'P0002';
  END IF;

  SELECT p.id INTO target_id
  FROM public.profiles p
  WHERE lower(trim(p.friend_code)) = normalized_code
  LIMIT 1;

  IF target_id IS NULL THEN
    RAISE EXCEPTION 'INVALID_FRIEND_CODE' USING ERRCODE = 'P0002';
  END IF;

  IF target_id = caller_id THEN
    RAISE EXCEPTION 'SELF_CONNECTION_NOT_ALLOWED' USING ERRCODE = 'P0001';
  END IF;

  u1 := LEAST(caller_id, target_id);
  u2 := GREATEST(caller_id, target_id);

  -- Serialize concurrent connection requests between the same pair of users
  -- to prevent unique-constraint races or missed reciprocal auto-accepts.
  PERFORM pg_advisory_xact_lock(hashtext(u1::text || ':' || u2::text));

  SELECT * INTO existing_row
  FROM public.connections c
  WHERE c.user1_id = u1 AND c.user2_id = u2
  FOR UPDATE;

  IF FOUND THEN
    IF existing_row.status = 'accepted' THEN
      RAISE EXCEPTION 'ALREADY_CONNECTED' USING ERRCODE = '23505';
    END IF;

    IF existing_row.requested_by = caller_id THEN
      -- Caller already has an outgoing pending request; return idempotently.
      RETURN QUERY
      SELECT
        existing_row.id,
        existing_row.user1_id,
        existing_row.user2_id,
        existing_row.status,
        existing_row.requested_by,
        existing_row.created_at;
      RETURN;
    END IF;

    -- Target already sent a pending request to caller; entering their code
    -- constitutes explicit mutual consent, so promote to accepted.
    UPDATE public.connections c
    SET status = 'accepted'
    WHERE c.id = existing_row.id
    RETURNING
      c.id,
      c.user1_id,
      c.user2_id,
      c.status,
      c.requested_by,
      c.created_at
    INTO existing_row;

    RETURN QUERY
    SELECT
      existing_row.id,
      existing_row.user1_id,
      existing_row.user2_id,
      existing_row.status,
      existing_row.requested_by,
      existing_row.created_at;
    RETURN;
  END IF;

  INSERT INTO public.connections (user1_id, user2_id, status, requested_by)
  VALUES (u1, u2, 'pending', caller_id)
  RETURNING
    public.connections.id,
    public.connections.user1_id,
    public.connections.user2_id,
    public.connections.status,
    public.connections.requested_by,
    public.connections.created_at
  INTO existing_row;

  RETURN QUERY
  SELECT
    existing_row.id,
    existing_row.user1_id,
    existing_row.user2_id,
    existing_row.status,
    existing_row.requested_by,
    existing_row.created_at;
END;
$$;

REVOKE ALL ON FUNCTION public.request_connection_by_friend_code(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_connection_by_friend_code(TEXT) TO authenticated;

-- 3b. Scoped peer profile lookup RPC.
-- Returns ONLY non-sensitive fields for:
--   * the caller themselves
--   * accepted or pending connection peers (so pending requests can display requester/recipient)
--   * fellow members of a shared group
-- Never returns friend_code, email, or created_at.
-- Hides share_my_colleges (returns false) unless caller is the owner or an accepted connection.
CREATE OR REPLACE FUNCTION public.get_peer_profiles(target_ids UUID[])
RETURNS TABLE (
  id UUID,
  username TEXT,
  display_name TEXT,
  share_my_colleges BOOLEAN,
  is_connected BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
DECLARE
  caller_id UUID;
BEGIN
  caller_id := auth.uid();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;

  IF target_ids IS NULL OR cardinality(target_ids) = 0 THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT
    p.id,
    CASE
      WHEN p.id <> caller_id AND p.username IS NOT NULL AND p.username LIKE '%@%' THEN NULL
      ELSE p.username
    END AS username,
    CASE
      WHEN p.display_name IS NOT NULL AND p.display_name LIKE '%@%' THEN NULL
      ELSE p.display_name
    END AS display_name,
    CASE
      WHEN p.id = caller_id THEN COALESCE(p.share_my_colleges, FALSE)
      WHEN EXISTS (
        SELECT 1
        FROM public.connections c
        WHERE c.user1_id = LEAST(caller_id, p.id)
          AND c.user2_id = GREATEST(caller_id, p.id)
          AND c.status = 'accepted'
      ) THEN COALESCE(p.share_my_colleges, FALSE)
      ELSE FALSE
    END AS share_my_colleges,
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.user1_id = LEAST(caller_id, p.id)
        AND c.user2_id = GREATEST(caller_id, p.id)
        AND c.status = 'accepted'
    ) AS is_connected
  FROM public.profiles p
  WHERE p.id = ANY(target_ids)
    AND (
      p.id = caller_id
      OR EXISTS (
        SELECT 1
        FROM public.connections c
        WHERE c.user1_id = LEAST(caller_id, p.id)
          AND c.user2_id = GREATEST(caller_id, p.id)
      )
      OR EXISTS (
        SELECT 1
        FROM public.group_members gm1
        JOIN public.group_members gm2 ON gm1.group_id = gm2.group_id
        WHERE gm1.user_id = caller_id
          AND gm2.user_id = p.id
      )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_peer_profiles(UUID[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_peer_profiles(UUID[]) TO authenticated;

-- 3c. Scoped friend shared-colleges RPC.
-- Replaces direct peer SELECT access on private_colleges.
-- Requires an accepted connection (or self-preview) and share_my_colleges = true.
-- Explicitly omits private `notes`, `requirements`, and `user_id`.
CREATE OR REPLACE FUNCTION public.get_friend_shared_colleges(friend_uuid UUID)
RETURNS TABLE (
  id UUID,
  name TEXT,
  app_open_date DATE,
  app_deadline DATE,
  common_app_status TEXT,
  progress_status TEXT,
  created_at TIMESTAMP WITH TIME ZONE
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
STABLE
AS $$
DECLARE
  caller_id UUID;
  sharing_enabled BOOLEAN;
BEGIN
  caller_id := auth.uid();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;

  IF friend_uuid IS NULL THEN
    RAISE EXCEPTION 'FRIEND_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF friend_uuid <> caller_id THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.user1_id = LEAST(caller_id, friend_uuid)
        AND c.user2_id = GREATEST(caller_id, friend_uuid)
        AND c.status = 'accepted'
    ) THEN
      RAISE EXCEPTION 'NOT_CONNECTED' USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT p.share_my_colleges INTO sharing_enabled
  FROM public.profiles p
  WHERE p.id = friend_uuid;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'FRIEND_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;

  IF COALESCE(sharing_enabled, FALSE) = FALSE THEN
    RAISE EXCEPTION 'SHARING_DISABLED' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    pc.id,
    pc.name,
    pc.app_open_date,
    pc.app_deadline,
    pc.common_app_status,
    pc.progress_status,
    pc.created_at
  FROM public.private_colleges pc
  WHERE pc.user_id = friend_uuid
  ORDER BY pc.created_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_friend_shared_colleges(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_friend_shared_colleges(UUID) TO authenticated;

-- ============================================================================
-- 4. ROW LEVEL SECURITY POLICIES (EXPLICIT & HARDENED)
-- ============================================================================

-- Ensure RLS is enabled on all application tables and remove ALL pre-existing
-- policies on them so no legacy permissive policy with an unexpected name can
-- survive alongside the hardened policies below.
DO $$
DECLARE
  pol RECORD;
  target_tables TEXT[] := ARRAY[
    'profiles',
    'connections',
    'tasks',
    'private_colleges',
    'shared_colleges',
    'shared_college_progress',
    'votes',
    'groups',
    'group_members',
    'group_colleges',
    'group_college_progress',
    'group_college_votes'
  ];
  tbl TEXT;
BEGIN
  FOREACH tbl IN ARRAY target_tables LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', tbl);
    FOR pol IN
      SELECT policyname
      FROM pg_policies
      WHERE schemaname = 'public'
        AND tablename = tbl
    LOOP
      EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', pol.policyname, tbl);
    END LOOP;
  END LOOP;
END $$;

-- Ensure performance indexes exist (parity with fresh schema).
CREATE INDEX IF NOT EXISTS idx_group_colleges_group_id ON public.group_colleges (group_id);
CREATE INDEX IF NOT EXISTS idx_group_college_progress_user ON public.group_college_progress (user_id);
CREATE INDEX IF NOT EXISTS idx_group_college_votes_college ON public.group_college_votes (group_college_id);

-- 4a. Profiles: strictly owner-only direct access.
CREATE POLICY "Users can view own profile" ON public.profiles
  FOR SELECT USING (auth.uid() = id);

CREATE POLICY "Users can insert own profile" ON public.profiles
  FOR INSERT WITH CHECK (auth.uid() = id);

CREATE POLICY "Users can update own profile" ON public.profiles
  FOR UPDATE
  USING (auth.uid() = id)
  WITH CHECK (auth.uid() = id);

-- 4b. Connections: revoke direct client INSERT; allow peer SELECT, recipient
-- pending->accepted UPDATE, and peer DELETE.
REVOKE INSERT ON public.connections FROM PUBLIC, anon, authenticated;

DROP POLICY IF EXISTS "Users can view own connections" ON public.connections;
DROP POLICY IF EXISTS "Users can insert connections" ON public.connections;
DROP POLICY IF EXISTS "Recipients can accept pending connections" ON public.connections;
DROP POLICY IF EXISTS "Users can delete connections" ON public.connections;

CREATE POLICY "Users can view own connections" ON public.connections
  FOR SELECT USING (auth.uid() = user1_id OR auth.uid() = user2_id);

CREATE POLICY "Recipients can accept pending connections" ON public.connections
  FOR UPDATE
  USING (
    (auth.uid() = user1_id OR auth.uid() = user2_id)
    AND status = 'pending'
    AND requested_by IS NOT NULL
    AND auth.uid() <> requested_by
  )
  WITH CHECK (
    (auth.uid() = user1_id OR auth.uid() = user2_id)
    AND status = 'accepted'
    AND requested_by IS NOT NULL
    AND auth.uid() <> requested_by
  );

CREATE POLICY "Users can delete connections" ON public.connections
  FOR DELETE USING (auth.uid() = user1_id OR auth.uid() = user2_id);

-- 4b-2. Tasks: strictly owner-only with explicit WITH CHECK.
CREATE POLICY "Users can manage own tasks" ON public.tasks
  FOR ALL
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- 4c. Private Colleges: strictly owner-only (peer access moved to safe RPC).
DROP POLICY IF EXISTS "Users can manage own colleges" ON public.private_colleges;
DROP POLICY IF EXISTS "Connected users can view if sharing enabled" ON public.private_colleges;
DROP POLICY IF EXISTS "Users can view own private colleges" ON public.private_colleges;
DROP POLICY IF EXISTS "Users can insert own private colleges" ON public.private_colleges;
DROP POLICY IF EXISTS "Users can update own private colleges" ON public.private_colleges;
DROP POLICY IF EXISTS "Users can delete own private colleges" ON public.private_colleges;

CREATE POLICY "Users can view own private colleges" ON public.private_colleges
  FOR SELECT USING (auth.uid() = user_id);

CREATE POLICY "Users can insert own private colleges" ON public.private_colleges
  FOR INSERT WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can update own private colleges" ON public.private_colleges
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can delete own private colleges" ON public.private_colleges
  FOR DELETE USING (auth.uid() = user_id);

-- 4d. Shared Colleges: require accepted connection + explicit operation policies.
DROP POLICY IF EXISTS "Connection members can manage shared colleges" ON public.shared_colleges;
DROP POLICY IF EXISTS "Accepted connection members can view shared colleges" ON public.shared_colleges;
DROP POLICY IF EXISTS "Accepted connection members can insert shared colleges" ON public.shared_colleges;
DROP POLICY IF EXISTS "Accepted connection members can update shared colleges" ON public.shared_colleges;
DROP POLICY IF EXISTS "Accepted connection members can delete shared colleges" ON public.shared_colleges;

CREATE POLICY "Accepted connection members can view shared colleges" ON public.shared_colleges
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can insert shared colleges" ON public.shared_colleges
  FOR INSERT WITH CHECK (
    auth.uid() = added_by
    AND EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can update shared colleges" ON public.shared_colleges
  FOR UPDATE
  USING (
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  )
  WITH CHECK (
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can delete shared colleges" ON public.shared_colleges
  FOR DELETE USING (
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

-- 4e. Shared College Progress: require accepted connection + own-row mutations.
DROP POLICY IF EXISTS "Connection members can manage their own progress" ON public.shared_college_progress;
DROP POLICY IF EXISTS "Connection members can view partner progress" ON public.shared_college_progress;
DROP POLICY IF EXISTS "Accepted connection members can view shared progress" ON public.shared_college_progress;
DROP POLICY IF EXISTS "Accepted connection members can insert own shared progress" ON public.shared_college_progress;
DROP POLICY IF EXISTS "Accepted connection members can update own shared progress" ON public.shared_college_progress;
DROP POLICY IF EXISTS "Accepted connection members can delete own shared progress" ON public.shared_college_progress;

CREATE POLICY "Accepted connection members can view shared progress" ON public.shared_college_progress
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = shared_college_progress.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can insert own shared progress" ON public.shared_college_progress
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = shared_college_progress.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can update own shared progress" ON public.shared_college_progress
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = shared_college_progress.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  )
  WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = shared_college_progress.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can delete own shared progress" ON public.shared_college_progress
  FOR DELETE USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = shared_college_progress.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

-- 4f. Votes: require accepted connection + own-row mutations.
DROP POLICY IF EXISTS "Connection members can manage their own votes" ON public.votes;
DROP POLICY IF EXISTS "Connection members can view partner votes" ON public.votes;
DROP POLICY IF EXISTS "Accepted connection members can view shared votes" ON public.votes;
DROP POLICY IF EXISTS "Accepted connection members can insert own shared votes" ON public.votes;
DROP POLICY IF EXISTS "Accepted connection members can update own shared votes" ON public.votes;
DROP POLICY IF EXISTS "Accepted connection members can delete own shared votes" ON public.votes;

CREATE POLICY "Accepted connection members can view shared votes" ON public.votes
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = votes.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can insert own shared votes" ON public.votes
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = votes.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can update own shared votes" ON public.votes
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = votes.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  )
  WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = votes.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can delete own shared votes" ON public.votes
  FOR DELETE USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.shared_colleges sc
      JOIN public.connections c ON sc.connection_id = c.id
      WHERE sc.id = votes.shared_college_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

-- 4g. Groups: block group ownership takeover; restrict UPDATE/DELETE to creator.
DROP POLICY IF EXISTS "Group members can view groups" ON public.groups;
DROP POLICY IF EXISTS "Authenticated users can create groups" ON public.groups;
DROP POLICY IF EXISTS "Group creators or members can update group" ON public.groups;
DROP POLICY IF EXISTS "Group creators can update group" ON public.groups;
DROP POLICY IF EXISTS "Group creators can delete group" ON public.groups;

CREATE POLICY "Group members can view groups" ON public.groups
  FOR SELECT USING (
    public.is_group_member(id, auth.uid()) OR created_by = auth.uid()
  );

CREATE POLICY "Authenticated users can create groups" ON public.groups
  FOR INSERT WITH CHECK (
    auth.uid() = created_by
  );

CREATE POLICY "Group creators can update group" ON public.groups
  FOR UPDATE
  USING (created_by = auth.uid())
  WITH CHECK (created_by = auth.uid());

CREATE POLICY "Group creators can delete group" ON public.groups
  FOR DELETE USING (
    created_by = auth.uid()
  );

-- 4h. Group Members: creator-only initial owner membership, no direct UPDATE,
-- self-leave or creator-kick DELETE.
DROP POLICY IF EXISTS "Group members can view group membership" ON public.group_members;
DROP POLICY IF EXISTS "Group creator can add own initial membership" ON public.group_members;
DROP POLICY IF EXISTS "Users can remove membership" ON public.group_members;

CREATE POLICY "Group members can view group membership" ON public.group_members
  FOR SELECT USING (
    public.is_group_member(group_id, auth.uid()) OR user_id = auth.uid()
  );

CREATE POLICY "Group creator can add own initial membership" ON public.group_members
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND role = 'owner'
    AND EXISTS (
      SELECT 1
      FROM public.groups g
      WHERE g.id = group_members.group_id
        AND g.created_by = auth.uid()
    )
  );

CREATE POLICY "Users can remove membership" ON public.group_members
  FOR DELETE USING (
    auth.uid() = user_id
    OR EXISTS (
      SELECT 1
      FROM public.groups g
      WHERE g.id = group_members.group_id
        AND g.created_by = auth.uid()
    )
  );

-- 4i. Group Colleges: require active membership for SELECT/INSERT/UPDATE, and
-- require active membership (when added_by) or group ownership for DELETE.
DROP POLICY IF EXISTS "Group members can view group colleges" ON public.group_colleges;
DROP POLICY IF EXISTS "Group members can insert group colleges" ON public.group_colleges;
DROP POLICY IF EXISTS "Group members can update group colleges" ON public.group_colleges;
DROP POLICY IF EXISTS "Group members can delete group colleges" ON public.group_colleges;

CREATE POLICY "Group members can view group colleges" ON public.group_colleges
  FOR SELECT USING (
    public.is_group_member(group_id, auth.uid())
  );

CREATE POLICY "Group members can insert group colleges" ON public.group_colleges
  FOR INSERT WITH CHECK (
    public.is_group_member(group_id, auth.uid())
    AND auth.uid() = added_by
  );

CREATE POLICY "Group members can update group colleges" ON public.group_colleges
  FOR UPDATE
  USING (public.is_group_member(group_id, auth.uid()))
  WITH CHECK (public.is_group_member(group_id, auth.uid()));

CREATE POLICY "Group members can delete group colleges" ON public.group_colleges
  FOR DELETE USING (
    (
      added_by = auth.uid()
      AND public.is_group_member(group_id, auth.uid())
    )
    OR EXISTS (
      SELECT 1
      FROM public.groups g
      WHERE g.id = group_colleges.group_id
        AND g.created_by = auth.uid()
    )
  );

-- 4j. Group College Progress: enforce active group membership on SELECT, INSERT,
-- UPDATE, and DELETE so removed members cannot mutate historical data.
DROP POLICY IF EXISTS "Group members can view progress in group colleges" ON public.group_college_progress;
DROP POLICY IF EXISTS "Users can insert their own group college progress" ON public.group_college_progress;
DROP POLICY IF EXISTS "Users can update their own group college progress" ON public.group_college_progress;
DROP POLICY IF EXISTS "Users can delete their own group college progress" ON public.group_college_progress;

CREATE POLICY "Group members can view progress in group colleges" ON public.group_college_progress
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can insert their own group college progress" ON public.group_college_progress
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can update their own group college progress" ON public.group_college_progress
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  )
  WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can delete their own group college progress" ON public.group_college_progress
  FOR DELETE USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

-- 4k. Group College Votes: enforce active group membership on SELECT, INSERT,
-- UPDATE, and DELETE so removed members cannot mutate votes.
DROP POLICY IF EXISTS "Group members can view votes in group colleges" ON public.group_college_votes;
DROP POLICY IF EXISTS "Users can insert their own group college vote" ON public.group_college_votes;
DROP POLICY IF EXISTS "Users can update their own group college vote" ON public.group_college_votes;
DROP POLICY IF EXISTS "Users can delete their own group college vote" ON public.group_college_votes;

CREATE POLICY "Group members can view votes in group colleges" ON public.group_college_votes
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can insert their own group college vote" ON public.group_college_votes
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can update their own group college vote" ON public.group_college_votes
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  )
  WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can delete their own group college vote" ON public.group_college_votes
  FOR DELETE USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1
      FROM public.group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

-- ============================================================================
-- 5. IMMUTABLE OWNERSHIP, IDENTITY & PARENT-REFERENCE TRIGGERS
-- ============================================================================
-- Separate per-table BEFORE UPDATE trigger functions avoid PL/pgSQL record
-- caching errors across heterogeneous table schemas while rejecting any
-- client-side mutation of ownership/parent/identity columns and silently
-- preserving server-assigned created_at timestamps.

CREATE OR REPLACE FUNCTION public.lock_profiles_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.friend_code IS DISTINCT FROM OLD.friend_code THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: id and friend_code cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_profiles_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_profiles_immutable_columns ON public.profiles;
CREATE TRIGGER trg_lock_profiles_immutable_columns
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.lock_profiles_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_connections_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.user1_id IS DISTINCT FROM OLD.user1_id
     OR NEW.user2_id IS DISTINCT FROM OLD.user2_id
     OR NEW.requested_by IS DISTINCT FROM OLD.requested_by THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: connection identity columns cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_connections_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_connections_immutable_columns ON public.connections;
CREATE TRIGGER trg_lock_connections_immutable_columns
  BEFORE UPDATE ON public.connections
  FOR EACH ROW EXECUTE FUNCTION public.lock_connections_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_tasks_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: tasks id and user_id cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_tasks_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_tasks_immutable_columns ON public.tasks;
CREATE TRIGGER trg_lock_tasks_immutable_columns
  BEFORE UPDATE ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION public.lock_tasks_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_private_colleges_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: private_colleges id and user_id cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_private_colleges_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_private_colleges_immutable_columns ON public.private_colleges;
CREATE TRIGGER trg_lock_private_colleges_immutable_columns
  BEFORE UPDATE ON public.private_colleges
  FOR EACH ROW EXECUTE FUNCTION public.lock_private_colleges_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_shared_colleges_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.connection_id IS DISTINCT FROM OLD.connection_id
     OR NEW.added_by IS DISTINCT FROM OLD.added_by THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: shared_colleges id, connection_id, and added_by cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_shared_colleges_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_shared_colleges_immutable_columns ON public.shared_colleges;
CREATE TRIGGER trg_lock_shared_colleges_immutable_columns
  BEFORE UPDATE ON public.shared_colleges
  FOR EACH ROW EXECUTE FUNCTION public.lock_shared_colleges_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_shared_college_progress_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.shared_college_id IS DISTINCT FROM OLD.shared_college_id
     OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: shared_college_id and user_id cannot be modified' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_shared_college_progress_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_shared_college_progress_immutable_columns ON public.shared_college_progress;
CREATE TRIGGER trg_lock_shared_college_progress_immutable_columns
  BEFORE UPDATE ON public.shared_college_progress
  FOR EACH ROW EXECUTE FUNCTION public.lock_shared_college_progress_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_votes_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.shared_college_id IS DISTINCT FROM OLD.shared_college_id
     OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: shared_college_id and user_id cannot be modified' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_votes_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_votes_immutable_columns ON public.votes;
CREATE TRIGGER trg_lock_votes_immutable_columns
  BEFORE UPDATE ON public.votes
  FOR EACH ROW EXECUTE FUNCTION public.lock_votes_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_groups_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.created_by IS DISTINCT FROM OLD.created_by THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: groups id and created_by cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_groups_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_groups_immutable_columns ON public.groups;
CREATE TRIGGER trg_lock_groups_immutable_columns
  BEFORE UPDATE ON public.groups
  FOR EACH ROW EXECUTE FUNCTION public.lock_groups_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_group_colleges_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.group_id IS DISTINCT FROM OLD.group_id
     OR NEW.added_by IS DISTINCT FROM OLD.added_by THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: group_colleges id, group_id, and added_by cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_group_colleges_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_group_colleges_immutable_columns ON public.group_colleges;
CREATE TRIGGER trg_lock_group_colleges_immutable_columns
  BEFORE UPDATE ON public.group_colleges
  FOR EACH ROW EXECUTE FUNCTION public.lock_group_colleges_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_group_college_progress_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.group_college_id IS DISTINCT FROM OLD.group_college_id
     OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: group_college_id and user_id cannot be modified' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_group_college_progress_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_group_college_progress_immutable_columns ON public.group_college_progress;
CREATE TRIGGER trg_lock_group_college_progress_immutable_columns
  BEFORE UPDATE ON public.group_college_progress
  FOR EACH ROW EXECUTE FUNCTION public.lock_group_college_progress_immutable_columns();

CREATE OR REPLACE FUNCTION public.lock_group_college_votes_immutable_columns()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.group_college_id IS DISTINCT FROM OLD.group_college_id
     OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
    RAISE EXCEPTION 'IMMUTABLE_COLUMN_UPDATE: group_college_id and user_id cannot be modified' USING ERRCODE = '42501';
  END IF;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.lock_group_college_votes_immutable_columns() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_lock_group_college_votes_immutable_columns ON public.group_college_votes;
CREATE TRIGGER trg_lock_group_college_votes_immutable_columns
  BEFORE UPDATE ON public.group_college_votes
  FOR EACH ROW EXECUTE FUNCTION public.lock_group_college_votes_immutable_columns();

-- Rotate group join_code whenever a non-creator member is removed by someone else
-- (creator kick or admin removal) so a removed user cannot rejoin with the old code.
-- Voluntary self-leave (auth.uid() = OLD.user_id) leaves join_code unchanged.
CREATE OR REPLACE FUNCTION public.rotate_group_join_code_on_member_removal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  new_code TEXT;
BEGIN
  IF auth.uid() IS NOT DISTINCT FROM OLD.user_id THEN
    RETURN OLD;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.groups g
    WHERE g.id = OLD.group_id
      AND g.created_by <> OLD.user_id
  ) THEN
    RETURN OLD;
  END IF;

  LOOP
    new_code := substring(md5(random()::text || clock_timestamp()::text || OLD.user_id::text) from 1 for 8);
    EXIT WHEN NOT EXISTS (
      SELECT 1
      FROM public.groups g
      WHERE lower(g.join_code) = lower(new_code)
    );
  END LOOP;

  UPDATE public.groups
  SET join_code = new_code
  WHERE id = OLD.group_id;

  RETURN OLD;
END;
$$;
REVOKE ALL ON FUNCTION public.rotate_group_join_code_on_member_removal() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_rotate_group_join_code_on_member_removal ON public.group_members;
CREATE TRIGGER trg_rotate_group_join_code_on_member_removal
  AFTER DELETE ON public.group_members
  FOR EACH ROW EXECUTE FUNCTION public.rotate_group_join_code_on_member_removal();

COMMIT;
