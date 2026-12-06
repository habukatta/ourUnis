-- Enable UUID extension
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ============================================================================
-- PROFILES
-- ============================================================================

CREATE TABLE profiles (
  id UUID REFERENCES auth.users(id) PRIMARY KEY,
  username TEXT,
  display_name TEXT,
  friend_code TEXT UNIQUE NOT NULL DEFAULT substring(md5(random()::text) from 1 for 8),
  share_my_colleges BOOLEAN NOT NULL DEFAULT false,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;

-- Case-insensitive unique index for usernames (allowing NULL for existing accounts)
CREATE UNIQUE INDEX IF NOT EXISTS idx_profiles_username_lower
  ON profiles (lower(username))
  WHERE username IS NOT NULL;

CREATE POLICY "Users can view own profile" ON profiles
  FOR SELECT USING (auth.uid() = id);
CREATE POLICY "Users can insert own profile" ON profiles
  FOR INSERT WITH CHECK (auth.uid() = id);
CREATE POLICY "Users can update own profile" ON profiles
  FOR UPDATE
  USING (auth.uid() = id)
  WITH CHECK (auth.uid() = id);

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
CREATE OR REPLACE TRIGGER trg_lock_profiles_immutable_columns
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.lock_profiles_immutable_columns();

-- Secure RPC function to check username availability during sign-up and rename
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
    SELECT 1 FROM public.profiles p
    WHERE lower(p.username) = normalized
      AND (auth.uid() IS NULL OR p.id <> auth.uid())
  );
END;
$$;

REVOKE ALL ON FUNCTION public.check_username_available(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_username_available(TEXT) TO anon, authenticated;

-- Trigger to create profile on signup (uses neutral fallback; never stores email in display_name)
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

CREATE OR REPLACE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE PROCEDURE public.handle_new_user();

-- ============================================================================
-- CONNECTIONS (Consent-Based Pending -> Accepted Workflow)
-- ============================================================================

CREATE TABLE connections (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user1_id UUID REFERENCES profiles(id) NOT NULL,
  user2_id UUID REFERENCES profiles(id) NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted')),
  requested_by UUID REFERENCES profiles(id) ON DELETE SET NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
  UNIQUE(user1_id, user2_id),
  CHECK (user1_id < user2_id),
  CHECK (status = 'accepted' OR requested_by IS NOT NULL),
  CHECK (requested_by IS NULL OR requested_by = user1_id OR requested_by = user2_id)
);
ALTER TABLE connections ENABLE ROW LEVEL SECURITY;

CREATE UNIQUE INDEX IF NOT EXISTS idx_connections_normalized_pair
  ON connections (LEAST(user1_id, user2_id), GREATEST(user1_id, user2_id));

-- Direct client INSERT is disallowed; connections must be requested via request_connection_by_friend_code()
REVOKE INSERT ON public.connections FROM PUBLIC, anon, authenticated;

CREATE POLICY "Users can view own connections" ON connections
  FOR SELECT USING (auth.uid() = user1_id OR auth.uid() = user2_id);

CREATE POLICY "Recipients can accept pending connections" ON connections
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

CREATE POLICY "Users can delete connections" ON connections
  FOR DELETE USING (auth.uid() = user1_id OR auth.uid() = user2_id);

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
CREATE OR REPLACE TRIGGER trg_lock_connections_immutable_columns
  BEFORE UPDATE ON public.connections
  FOR EACH ROW EXECUTE FUNCTION public.lock_connections_immutable_columns();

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

-- ============================================================================
-- TASKS
-- ============================================================================

CREATE TABLE tasks (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id UUID REFERENCES profiles(id) NOT NULL DEFAULT auth.uid(),
  title TEXT NOT NULL,
  notes TEXT,
  due_date TIMESTAMP WITH TIME ZONE,
  is_completed BOOLEAN DEFAULT false,
  category TEXT NOT NULL,
  priority INT DEFAULT 0,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE tasks ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can manage own tasks" ON tasks
  FOR ALL
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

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
CREATE OR REPLACE TRIGGER trg_lock_tasks_immutable_columns
  BEFORE UPDATE ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION public.lock_tasks_immutable_columns();

-- ============================================================================
-- PRIVATE COLLEGES (Owner-only RLS; scoped peer metadata via RPC)
-- ============================================================================

CREATE TABLE private_colleges (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id UUID REFERENCES profiles(id) NOT NULL DEFAULT auth.uid(),
  name TEXT NOT NULL,
  app_open_date DATE,
  app_deadline DATE,
  common_app_status TEXT,
  progress_status TEXT,
  requirements TEXT,
  notes TEXT,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE private_colleges ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can view own private colleges" ON private_colleges
  FOR SELECT USING (auth.uid() = user_id);

CREATE POLICY "Users can insert own private colleges" ON private_colleges
  FOR INSERT WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can update own private colleges" ON private_colleges
  FOR UPDATE
  USING (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

CREATE POLICY "Users can delete own private colleges" ON private_colleges
  FOR DELETE USING (auth.uid() = user_id);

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
CREATE OR REPLACE TRIGGER trg_lock_private_colleges_immutable_columns
  BEFORE UPDATE ON public.private_colleges
  FOR EACH ROW EXECUTE FUNCTION public.lock_private_colleges_immutable_columns();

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
-- SHARED COLLEGES, PROGRESS & VOTES (Accepted Connections Only)
-- ============================================================================

CREATE TABLE shared_colleges (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  connection_id UUID REFERENCES connections(id) ON DELETE CASCADE NOT NULL,
  name TEXT NOT NULL,
  added_by UUID REFERENCES profiles(id) NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE shared_colleges ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Accepted connection members can view shared colleges" ON shared_colleges
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

CREATE POLICY "Accepted connection members can insert shared colleges" ON shared_colleges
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

CREATE POLICY "Accepted connection members can update shared colleges" ON shared_colleges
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

CREATE POLICY "Accepted connection members can delete shared colleges" ON shared_colleges
  FOR DELETE USING (
    EXISTS (
      SELECT 1
      FROM public.connections c
      WHERE c.id = shared_colleges.connection_id
        AND c.status = 'accepted'
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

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
CREATE OR REPLACE TRIGGER trg_lock_shared_colleges_immutable_columns
  BEFORE UPDATE ON public.shared_colleges
  FOR EACH ROW EXECUTE FUNCTION public.lock_shared_colleges_immutable_columns();

-- Shared College Progress (per user)
CREATE TABLE shared_college_progress (
  shared_college_id UUID REFERENCES shared_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) NOT NULL,
  app_status TEXT,
  interest_level INTEGER CHECK (interest_level IS NULL OR interest_level IN (0, 1, 2)),
  PRIMARY KEY (shared_college_id, user_id)
);
ALTER TABLE shared_college_progress ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Accepted connection members can view shared progress" ON shared_college_progress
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

CREATE POLICY "Accepted connection members can insert own shared progress" ON shared_college_progress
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

CREATE POLICY "Accepted connection members can update own shared progress" ON shared_college_progress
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

CREATE POLICY "Accepted connection members can delete own shared progress" ON shared_college_progress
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
CREATE OR REPLACE TRIGGER trg_lock_shared_college_progress_immutable_columns
  BEFORE UPDATE ON public.shared_college_progress
  FOR EACH ROW EXECUTE FUNCTION public.lock_shared_college_progress_immutable_columns();

-- Votes
CREATE TABLE votes (
  shared_college_id UUID REFERENCES shared_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) NOT NULL,
  vote_value INT NOT NULL CHECK (vote_value IN (-1, 0, 1)),
  PRIMARY KEY (shared_college_id, user_id)
);
ALTER TABLE votes ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Accepted connection members can view shared votes" ON votes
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

CREATE POLICY "Accepted connection members can insert own shared votes" ON votes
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

CREATE POLICY "Accepted connection members can update own shared votes" ON votes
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

CREATE POLICY "Accepted connection members can delete own shared votes" ON votes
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
CREATE OR REPLACE TRIGGER trg_lock_votes_immutable_columns
  BEFORE UPDATE ON public.votes
  FOR EACH ROW EXECUTE FUNCTION public.lock_votes_immutable_columns();

-- ============================================================================
-- GROUPS FEATURE
-- ============================================================================

-- Groups table
CREATE TABLE groups (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  name TEXT NOT NULL,
  join_code TEXT UNIQUE NOT NULL DEFAULT substring(md5(random()::text) from 1 for 8),
  created_by UUID REFERENCES profiles(id) NOT NULL DEFAULT auth.uid(),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE groups ENABLE ROW LEVEL SECURITY;

CREATE UNIQUE INDEX IF NOT EXISTS idx_groups_join_code_lower
  ON groups (lower(join_code));

-- Group Members table
CREATE TABLE group_members (
  group_id UUID REFERENCES groups(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) ON DELETE CASCADE NOT NULL,
  role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('owner', 'admin', 'member')),
  joined_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
  PRIMARY KEY (group_id, user_id)
);
ALTER TABLE group_members ENABLE ROW LEVEL SECURITY;

-- Helper security definer function to break recursion in group membership checks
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

-- Scoped peer profile lookup RPC (shared across connections and group members)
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

-- RLS for Groups
CREATE POLICY "Group members can view groups" ON groups
  FOR SELECT USING (
    public.is_group_member(id, auth.uid()) OR created_by = auth.uid()
  );

CREATE POLICY "Authenticated users can create groups" ON groups
  FOR INSERT WITH CHECK (
    auth.uid() = created_by
  );

CREATE POLICY "Group creators can update group" ON groups
  FOR UPDATE
  USING (created_by = auth.uid())
  WITH CHECK (created_by = auth.uid());

CREATE POLICY "Group creators can delete group" ON groups
  FOR DELETE USING (
    created_by = auth.uid()
  );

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
CREATE OR REPLACE TRIGGER trg_lock_groups_immutable_columns
  BEFORE UPDATE ON public.groups
  FOR EACH ROW EXECUTE FUNCTION public.lock_groups_immutable_columns();

-- Trigger to automatically add group creator as owner in group_members upon group creation
CREATE OR REPLACE FUNCTION public.handle_new_group()
RETURNS trigger AS $$
BEGIN
  INSERT INTO public.group_members (group_id, user_id, role)
  VALUES (new.id, new.created_by, 'owner')
  ON CONFLICT (group_id, user_id) DO NOTHING;
  RETURN new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.handle_new_group() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE TRIGGER on_group_created
  AFTER INSERT ON public.groups
  FOR EACH ROW EXECUTE PROCEDURE public.handle_new_group();

-- RLS for Group Members
CREATE POLICY "Group members can view group membership" ON group_members
  FOR SELECT USING (
    public.is_group_member(group_id, auth.uid()) OR user_id = auth.uid()
  );

-- Only the group creator can directly insert their own initial owner membership.
-- Normal users must join via the secure join_group_by_code() SECURITY DEFINER function.
CREATE POLICY "Group creator can add own initial membership" ON group_members
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND role = 'owner'
    AND EXISTS (
      SELECT 1 FROM groups g
      WHERE g.id = group_members.group_id AND g.created_by = auth.uid()
    )
  );

CREATE POLICY "Users can remove membership" ON group_members
  FOR DELETE USING (
    auth.uid() = user_id
    OR EXISTS (
      SELECT 1 FROM groups g
      WHERE g.id = group_members.group_id AND g.created_by = auth.uid()
    )
  );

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
CREATE OR REPLACE TRIGGER trg_rotate_group_join_code_on_member_removal
  AFTER DELETE ON public.group_members
  FOR EACH ROW EXECUTE FUNCTION public.rotate_group_join_code_on_member_removal();

-- Group Colleges table
CREATE TABLE group_colleges (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  group_id UUID REFERENCES groups(id) ON DELETE CASCADE NOT NULL,
  name TEXT NOT NULL,
  app_open_date DATE,
  app_deadline DATE,
  added_by UUID REFERENCES profiles(id) NOT NULL DEFAULT auth.uid(),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE group_colleges ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS idx_group_colleges_group_id ON group_colleges (group_id);

CREATE POLICY "Group members can view group colleges" ON group_colleges
  FOR SELECT USING (
    public.is_group_member(group_id, auth.uid())
  );

CREATE POLICY "Group members can insert group colleges" ON group_colleges
  FOR INSERT WITH CHECK (
    public.is_group_member(group_id, auth.uid()) AND auth.uid() = added_by
  );

CREATE POLICY "Group members can update group colleges" ON group_colleges
  FOR UPDATE
  USING (public.is_group_member(group_id, auth.uid()))
  WITH CHECK (public.is_group_member(group_id, auth.uid()));

CREATE POLICY "Group members can delete group colleges" ON group_colleges
  FOR DELETE USING (
    (
      added_by = auth.uid()
      AND public.is_group_member(group_id, auth.uid())
    )
    OR EXISTS (
      SELECT 1 FROM groups g
      WHERE g.id = group_colleges.group_id AND g.created_by = auth.uid()
    )
  );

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
CREATE OR REPLACE TRIGGER trg_lock_group_colleges_immutable_columns
  BEFORE UPDATE ON public.group_colleges
  FOR EACH ROW EXECUTE FUNCTION public.lock_group_colleges_immutable_columns();

-- Group College Progress table (per user, per group college)
CREATE TABLE group_college_progress (
  group_college_id UUID REFERENCES group_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) ON DELETE CASCADE NOT NULL DEFAULT auth.uid(),
  app_status TEXT DEFAULT 'Not Started',
  notes TEXT,
  interest_level INTEGER CHECK (interest_level IS NULL OR interest_level IN (0, 1, 2)),
  updated_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
  PRIMARY KEY (group_college_id, user_id)
);
ALTER TABLE group_college_progress ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS idx_group_college_progress_user ON group_college_progress (user_id);

CREATE POLICY "Group members can view progress in group colleges" ON group_college_progress
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can insert their own group college progress" ON group_college_progress
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can update their own group college progress" ON group_college_progress
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  )
  WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can delete their own group college progress" ON group_college_progress
  FOR DELETE USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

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
CREATE OR REPLACE TRIGGER trg_lock_group_college_progress_immutable_columns
  BEFORE UPDATE ON public.group_college_progress
  FOR EACH ROW EXECUTE FUNCTION public.lock_group_college_progress_immutable_columns();

-- Group College Votes table
CREATE TABLE group_college_votes (
  group_college_id UUID REFERENCES group_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) ON DELETE CASCADE NOT NULL DEFAULT auth.uid(),
  vote_value INT NOT NULL CHECK (vote_value IN (-1, 0, 1)),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
  PRIMARY KEY (group_college_id, user_id)
);
ALTER TABLE group_college_votes ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS idx_group_college_votes_college ON group_college_votes (group_college_id);

CREATE POLICY "Group members can view votes in group colleges" ON group_college_votes
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can insert their own group college vote" ON group_college_votes
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can update their own group college vote" ON group_college_votes
  FOR UPDATE
  USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  )
  WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

CREATE POLICY "Users can delete their own group college vote" ON group_college_votes
  FOR DELETE USING (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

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
CREATE OR REPLACE TRIGGER trg_lock_group_college_votes_immutable_columns
  BEFORE UPDATE ON public.group_college_votes
  FOR EACH ROW EXECUTE FUNCTION public.lock_group_college_votes_immutable_columns();

-- Secure RPC function to join a group using join code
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