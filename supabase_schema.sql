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