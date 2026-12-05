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
-- 1. SCHEMA & DATA CLEANUP (connections & profiles)
-- ============================================================================

-- 1a. Add connection consent columns (`status`, `requested_by`) safely.
-- Pre-existing connections have no `status` column yet; backfill them to
-- 'accepted' so existing user relationships continue working seamlessly, then
-- enforce DEFAULT 'pending' NOT NULL for all future requests.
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
    UPDATE public.connections SET status = 'accepted' WHERE status IS NULL;
    ALTER TABLE public.connections ALTER COLUMN status SET DEFAULT 'pending';
    ALTER TABLE public.connections ALTER COLUMN status SET NOT NULL;
  ELSE
    UPDATE public.connections SET status = 'accepted' WHERE status IS NULL;
    ALTER TABLE public.connections ALTER COLUMN status SET DEFAULT 'pending';
    ALTER TABLE public.connections ALTER COLUMN status SET NOT NULL;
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

-- Enforce valid connection statuses and ensure every pending request records
-- its requester and that requested_by is one of the two connection peers.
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

-- 1b. Scrub any email addresses previously copied into profiles.display_name
-- by the old handle_new_user() trigger fallback.
UPDATE public.profiles
SET display_name = COALESCE(
  NULLIF(trim(username), ''),
  'ourUnis User'
)
WHERE display_name IS NOT NULL
  AND display_name LIKE '%@%';

-- ============================================================================
-- 2. AUTH & HELPER FUNCTIONS (SECURITY DEFINER HARDENING)
-- ============================================================================

-- 2a. Remove unused get_email_for_username() RPC so anon/authenticated clients
-- cannot enumerate account emails by username.
REVOKE ALL ON FUNCTION public.get_email_for_username(TEXT) FROM PUBLIC, anon, authenticated;
DROP FUNCTION IF EXISTS public.get_email_for_username(TEXT);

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

-- 2e. Tighten join_group_by_code() grants explicitly.
REVOKE ALL ON FUNCTION public.join_group_by_code(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.join_group_by_code(TEXT) TO authenticated;

-- 2f. Harden handle_new_group() function grants.
REVOKE ALL ON FUNCTION public.handle_new_group() FROM PUBLIC, anon, authenticated;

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
    p.username,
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

  SELECT p.share_my_colleges INTO sharing_enabled
  FROM public.profiles p
  WHERE p.id = friend_uuid;

  IF NOT FOUND THEN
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

-- 4a. Profiles: strictly owner-only direct access.
DROP POLICY IF EXISTS "Public profiles are viewable by authenticated users" ON public.profiles;
DROP POLICY IF EXISTS "Users can view own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can update own profile" ON public.profiles;
DROP POLICY IF EXISTS "Users can insert own profile" ON public.profiles;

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

COMMIT;
