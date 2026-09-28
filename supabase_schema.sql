-- Enable UUID extension
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- Profiles
CREATE TABLE profiles (
  id UUID REFERENCES auth.users(id) PRIMARY KEY,
  username TEXT,
  display_name TEXT,
  friend_code TEXT UNIQUE NOT NULL DEFAULT substring(md5(random()::text) from 1 for 8),
  share_my_colleges BOOLEAN DEFAULT false,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;

-- Case-insensitive unique index for usernames (allowing NULL for existing accounts)
CREATE UNIQUE INDEX IF NOT EXISTS idx_profiles_username_lower 
  ON profiles (lower(username)) 
  WHERE username IS NOT NULL;

CREATE POLICY "Public profiles are viewable by authenticated users" ON profiles
  FOR SELECT USING (auth.role() = 'authenticated');
CREATE POLICY "Users can update own profile" ON profiles
  FOR UPDATE USING (auth.uid() = id);
CREATE POLICY "Users can insert own profile" ON profiles
  FOR INSERT WITH CHECK (auth.uid() = id);

-- Secure RPC function to check username availability during sign-up
CREATE OR REPLACE FUNCTION public.check_username_available(check_username TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE lower(username) = lower(trim(check_username))
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.check_username_available(TEXT) TO anon, authenticated;

-- Secure RPC function to resolve username to account email for sign-in
CREATE OR REPLACE FUNCTION public.get_email_for_username(lookup_username TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  matched_email TEXT;
BEGIN
  SELECT u.email INTO matched_email
  FROM auth.users u
  JOIN public.profiles p ON p.id = u.id
  WHERE lower(p.username) = lower(trim(lookup_username))
  LIMIT 1;
  
  RETURN matched_email;
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_email_for_username(TEXT) TO anon, authenticated;

-- Trigger to create profile on signup (extracts username from raw_user_meta_data if present)
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger AS $$
DECLARE
  extracted_username TEXT;
BEGIN
  extracted_username := trim(new.raw_user_meta_data->>'username');
  IF extracted_username = '' THEN
    extracted_username := NULL;
  END IF;

  INSERT INTO public.profiles (id, username, display_name)
  VALUES (
    new.id,
    extracted_username,
    COALESCE(extracted_username, new.email)
  );
  RETURN new;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE PROCEDURE public.handle_new_user();

-- Connections
CREATE TABLE connections (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user1_id UUID REFERENCES profiles(id) NOT NULL,
  user2_id UUID REFERENCES profiles(id) NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
  UNIQUE(user1_id, user2_id),
  CHECK (user1_id < user2_id)
);
ALTER TABLE connections ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can view own connections" ON connections
  FOR SELECT USING (auth.uid() = user1_id OR auth.uid() = user2_id);

CREATE POLICY "Users can insert connections" ON connections
  FOR INSERT WITH CHECK (auth.uid() = user1_id OR auth.uid() = user2_id);

CREATE POLICY "Users can delete connections" ON connections
  FOR DELETE USING (auth.uid() = user1_id OR auth.uid() = user2_id);

-- Tasks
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
  FOR ALL USING (auth.uid() = user_id);

-- Private Colleges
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

CREATE POLICY "Users can manage own colleges" ON private_colleges
  FOR ALL USING (auth.uid() = user_id);

CREATE POLICY "Connected users can view if sharing enabled" ON private_colleges
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM profiles
      WHERE id = private_colleges.user_id
        AND share_my_colleges = true
    )
    AND
    EXISTS (
      SELECT 1
      FROM connections c
      WHERE
        (c.user1_id = auth.uid() AND c.user2_id = private_colleges.user_id)
        OR
        (c.user1_id = private_colleges.user_id AND c.user2_id = auth.uid())
    )
  );

-- Shared Colleges
CREATE TABLE shared_colleges (
  id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  connection_id UUID REFERENCES connections(id) ON DELETE CASCADE NOT NULL,
  name TEXT NOT NULL,
  added_by UUID REFERENCES profiles(id) NOT NULL,
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL
);
ALTER TABLE shared_colleges ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Connection members can manage shared colleges" ON shared_colleges
  FOR ALL USING (
    EXISTS (
      SELECT 1
      FROM connections c
      WHERE c.id = shared_colleges.connection_id
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

-- Shared College Progress (per user)
CREATE TABLE shared_college_progress (
  shared_college_id UUID REFERENCES shared_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) NOT NULL,
  app_status TEXT,
  interest_level INTEGER CHECK (interest_level IS NULL OR interest_level IN (0, 1, 2)),
  PRIMARY KEY (shared_college_id, user_id)
);
ALTER TABLE shared_college_progress ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Connection members can manage their own progress" ON shared_college_progress
  FOR ALL USING (auth.uid() = user_id);

CREATE POLICY "Connection members can view partner progress" ON shared_college_progress
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM shared_colleges sc
      JOIN connections c ON sc.connection_id = c.id
      WHERE sc.id = shared_college_progress.shared_college_id
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

-- Votes
CREATE TABLE votes (
  shared_college_id UUID REFERENCES shared_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) NOT NULL,
  vote_value INT NOT NULL CHECK (vote_value IN (-1, 0, 1)),
  PRIMARY KEY (shared_college_id, user_id)
);
ALTER TABLE votes ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Connection members can manage their own votes" ON votes
  FOR ALL USING (auth.uid() = user_id);

CREATE POLICY "Connection members can view partner votes" ON votes
  FOR SELECT USING (
    EXISTS (
      SELECT 1
      FROM shared_colleges sc
      JOIN connections c ON sc.connection_id = c.id
      WHERE sc.id = votes.shared_college_id
        AND (c.user1_id = auth.uid() OR c.user2_id = auth.uid())
    )
  );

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
  SELECT EXISTS (
    SELECT 1 FROM public.group_members
    WHERE group_id = _group_id AND user_id = _user_id
  );
$$;

GRANT EXECUTE ON FUNCTION public.is_group_member(UUID, UUID) TO anon, authenticated;

-- RLS for Groups
-- Members can view their groups
CREATE POLICY "Group members can view groups" ON groups
  FOR SELECT USING (
    public.is_group_member(id, auth.uid()) OR created_by = auth.uid()
  );

-- Authenticated users can create groups
CREATE POLICY "Authenticated users can create groups" ON groups
  FOR INSERT WITH CHECK (
    auth.uid() = created_by
  );

-- Group creators/members can update group details
CREATE POLICY "Group creators or members can update group" ON groups
  FOR UPDATE USING (
    created_by = auth.uid() OR public.is_group_member(id, auth.uid())
  );

-- Group creators can delete group
CREATE POLICY "Group creators can delete group" ON groups
  FOR DELETE USING (
    created_by = auth.uid()
  );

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

CREATE OR REPLACE TRIGGER on_group_created
  AFTER INSERT ON public.groups
  FOR EACH ROW EXECUTE PROCEDURE public.handle_new_group();

-- RLS for Group Members
-- Members can view other members of their groups
CREATE POLICY "Group members can view group membership" ON group_members
  FOR SELECT USING (
    public.is_group_member(group_id, auth.uid()) OR user_id = auth.uid()
  );

-- Only the group creator can directly insert their own initial membership for their group.
-- Normal users must join via the secure join_group_by_code() SECURITY DEFINER function.
CREATE POLICY "Group creator can add own initial membership" ON group_members
  FOR INSERT WITH CHECK (
    auth.uid() = user_id
    AND EXISTS (
      SELECT 1 FROM groups g
      WHERE g.id = group_members.group_id AND g.created_by = auth.uid()
    )
  );

-- Users can leave a group (delete their own membership) or creator can remove members
CREATE POLICY "Users can remove membership" ON group_members
  FOR DELETE USING (
    auth.uid() = user_id
    OR EXISTS (
      SELECT 1 FROM groups g
      WHERE g.id = group_members.group_id AND g.created_by = auth.uid()
    )
  );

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

-- RLS for Group Colleges
-- Members can view group colleges
CREATE POLICY "Group members can view group colleges" ON group_colleges
  FOR SELECT USING (
    public.is_group_member(group_id, auth.uid())
  );

-- Group members can add colleges to the group
CREATE POLICY "Group members can insert group colleges" ON group_colleges
  FOR INSERT WITH CHECK (
    public.is_group_member(group_id, auth.uid()) AND auth.uid() = added_by
  );

-- Group members can update colleges in their group
CREATE POLICY "Group members can update group colleges" ON group_colleges
  FOR UPDATE USING (
    public.is_group_member(group_id, auth.uid())
  );

-- College creator or group owner can remove colleges
CREATE POLICY "Group members can delete group colleges" ON group_colleges
  FOR DELETE USING (
    added_by = auth.uid()
    OR EXISTS (
      SELECT 1 FROM groups g
      WHERE g.id = group_colleges.group_id AND g.created_by = auth.uid()
    )
  );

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

-- RLS for Group College Progress
-- Members of the group can view all members' progress/interest in that group college
CREATE POLICY "Group members can view progress in group colleges" ON group_college_progress
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_progress.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

-- Members can manage their own progress records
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
  FOR UPDATE USING (
    auth.uid() = user_id
  );

CREATE POLICY "Users can delete their own group college progress" ON group_college_progress
  FOR DELETE USING (
    auth.uid() = user_id
  );

-- Group College Votes table (clean group-specific structure)
CREATE TABLE group_college_votes (
  group_college_id UUID REFERENCES group_colleges(id) ON DELETE CASCADE NOT NULL,
  user_id UUID REFERENCES profiles(id) ON DELETE CASCADE NOT NULL DEFAULT auth.uid(),
  vote_value INT NOT NULL CHECK (vote_value IN (-1, 0, 1)),
  created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
  PRIMARY KEY (group_college_id, user_id)
);
ALTER TABLE group_college_votes ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS idx_group_college_votes_college ON group_college_votes (group_college_id);

-- RLS for Group College Votes
-- Members can view all votes on group colleges in their groups
CREATE POLICY "Group members can view votes in group colleges" ON group_college_votes
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM group_colleges gc
      WHERE gc.id = group_college_votes.group_college_id
        AND public.is_group_member(gc.group_id, auth.uid())
    )
  );

-- Users can manage their own vote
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
  FOR UPDATE USING (
    auth.uid() = user_id
  );

CREATE POLICY "Users can delete their own group college vote" ON group_college_votes
  FOR DELETE USING (
    auth.uid() = user_id
  );

-- Secure RPC function to join a group using join code
-- This safely allows an authenticated user to lookup and join by code without granting blanket SELECT access on all groups
CREATE OR REPLACE FUNCTION public.join_group_by_code(code_input TEXT)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  target_group_id UUID;
  caller_id UUID;
BEGIN
  caller_id := auth.uid();
  IF caller_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  SELECT id INTO target_group_id
  FROM public.groups
  WHERE lower(trim(join_code)) = lower(trim(code_input))
  LIMIT 1;

  IF target_group_id IS NULL THEN
    RAISE EXCEPTION 'Group with code % not found', code_input;
  END IF;

  -- Insert membership (idempotent if already a member)
  INSERT INTO public.group_members (group_id, user_id, role)
  VALUES (target_group_id, caller_id, 'member')
  ON CONFLICT (group_id, user_id) DO NOTHING;

  RETURN target_group_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.join_group_by_code(TEXT) TO authenticated;