# ourUnis 3-Account Security & Reliability Verification Plan

This manual verification plan validates the database migration (`supabase/migrations/20261205000000_security_remediation.sql`), RLS policies, hardened RPCs, immutable-column triggers, and updated SwiftUI client flows before releasing **ourUnis** to trusted testers.

> **Environment Note:** Execute this plan against your staging/live Supabase project and a fresh macOS Xcode build. Do **not** run destructive tests on production user data without taking a backup first.

---

## Test Accounts & Setup

Create three distinct verified Supabase test accounts and record their UUIDs and Bearer JWTs (obtainable from a debug sign-in or Supabase Auth):

| Account | Role in Tests | Key Test Data |
| :--- | :--- | :--- |
| **Account A** | Group Creator & Data Owner | Owns `private_colleges` containing sensitive `notes` and `requirements`; `share_my_colleges = false` initially; creates **Group Alpha** (`group_id_A`, `join_code_A`). |
| **Account B** | Connected Friend & Regular Group Member | Joins **Group Alpha** via `join_code_A`; connects with **Account A** via consent flow. |
| **Account C** | Unrelated Attacker / Outsider | Not connected to A or B; not a member of **Group Alpha**. |

Set shell variables when testing PostgREST endpoints via `curl`:

```bash
export SUPABASE_URL="https://<project-ref>.supabase.co"
export ANON_KEY="<your-supabase-anon-key>"
export JWT_A="<account-a-access-token>"
export JWT_B="<account-b-access-token>"
export JWT_C="<account-c-access-token>"
```

---

## Part 1 — Database & RLS Security Verification (15 Core Checks)

### Test 1: Direct `connections` `INSERT` Blocked
- **Action:** Using `JWT_C`, send a direct `POST $SUPABASE_URL/rest/v1/connections` with `{ "user1_id": "<min(A,C)>", "user2_id": "<max(A,C)>", "status": "accepted" }`.
- **Expected:** Fails with HTTP `401`/`403` (`permission denied for table connections`). Direct inserts are revoked from `PUBLIC`, `anon`, and `authenticated`.

### Test 2: Friend-Code Connection Starts `pending` (Consent Required)
- **Action:** In the app (or via RPC `POST /rest/v1/rpc/request_connection_by_friend_code` with `{"code_input": "<A_friend_code>"}`), Account B requests a connection using Account A's friend code.
- **Expected:**
  - Succeeds and creates 1 row with `status = 'pending'` and `requested_by = <B_id>`.
  - Account B appears under **Sent Requests**; Account A sees Account B under **Incoming Requests** (Accept / Decline).
  - Re-calling `request_connection_by_friend_code` with A's code by B returns the existing `pending` row idempotently without auto-accepting.
  - Self-connection (`A` using A's own code) fails with `SELF_CONNECTION_NOT_ALLOWED`.

### Test 3: Requester Cannot Self-Accept a Pending Connection
- **Action:** While connection `(A, B)` is `pending` with `requested_by = B`, use `JWT_B` to `PATCH /rest/v1/connections?id=eq.<conn_id>` with `{"status": "accepted"}`.
- **Expected:** Update modifies 0 rows / is denied by RLS (`auth.uid() <> requested_by`). Only Account A can accept (`PATCH` succeeds with `JWT_A`).

### Test 4: Pending Connections Cannot Access Shared Data or Private Colleges
- **Action:** Before Account A accepts B's request:
  1. Using `JWT_B`, call `POST /rest/v1/rpc/get_friend_shared_colleges` with `{"friend_uuid": "<A_id>"}`.
  2. Using `JWT_B`, query `shared_colleges`, `shared_college_progress`, `votes`, and attempt to `INSERT` into `shared_colleges` for `connection_id = <conn_id>`.
- **Expected:**
  - `get_friend_shared_colleges` raises `NOT_CONNECTED`.
  - Direct `SELECT`/`INSERT` on `shared_colleges`, `shared_college_progress`, and `votes` return 0 rows or fail RLS (`status = 'accepted'` required).

### Test 5: Peer `profiles` Isolation & Friend Code Protection
- **Action:** Using `JWT_B` and `JWT_C`, query `GET /rest/v1/profiles?id=eq.<A_id>&select=*`. Also call `POST /rest/v1/rpc/get_peer_profiles` with `{"target_ids": ["<A_id>"]}` as Account B (both before/after connecting) and as Account C.
- **Expected:**
  - Direct `profiles` query returns `[]` (only own profile readable via RLS).
  - `get_peer_profiles` never returns `friend_code` or any email address.
  - For Account C (unconnected, not in shared group), `get_peer_profiles` returns `[]`.
  - For connected Account B, `get_peer_profiles` returns `id`, `username`, `display_name`, `share_my_colleges`, and `is_connected = true`.

### Test 6: `private_colleges` Owner-Only RLS & Hidden Notes/Requirements
- **Action:** With Account A and B connected (accepted) and Account A having `share_my_colleges = true`:
  1. Using `JWT_B`, query `GET /rest/v1/private_colleges?user_id=eq.<A_id>&select=*`.
  2. Using `JWT_B`, call `POST /rest/v1/rpc/get_friend_shared_colleges` with `{"friend_uuid": "<A_id>"}`.
- **Expected:**
  - Direct `private_colleges` query returns `[]` for Account B.
  - `get_friend_shared_colleges` returns only `(id, name, app_open_date, app_deadline, common_app_status, progress_status, created_at)` — `notes`, `requirements`, and `user_id` are completely absent.

### Test 7: `share_my_colleges` Privacy Masking & Toggle Enforcement
- **Action:**
  1. Account A sets `share_my_colleges = false`. Account B calls `get_friend_shared_colleges(A)` and opens A's `FriendProfileView`.
  2. In **Group Alpha** (if A and B are NOT directly connected), Account B calls `get_peer_profiles([A])` and opens A's `FriendProfileView` from `ViewGroupMembersSheet`.
- **Expected:**
  - When connected and sharing is off, `get_friend_shared_colleges` raises `SHARING_DISABLED`, and UI shows **"College sharing is turned off"**.
  - When A and B are only group members (not accepted friends), `get_peer_profiles` masks `share_my_colleges` to `false` and `is_connected` to `false`, and UI shows **"Connect to view colleges"**.

### Test 8: `groups` `UPDATE` Restricted to Creator & `created_by` Immutable
- **Action:**
  1. Using `JWT_B` (regular member) and `JWT_C` (unrelated), `PATCH /rest/v1/groups?id=eq.<group_id_A>` with `{"name": "Hijacked", "created_by": "<B_id>"}`.
  2. Using `JWT_A` (creator), `PATCH /rest/v1/groups?id=eq.<group_id_A>` with `{"created_by": "<B_id>"}` or `{"id": "<new_uuid>"}`.
- **Expected:**
  - `JWT_B` and `JWT_C` affect 0 rows / fail RLS (`created_by = auth.uid()`).
  - `JWT_A` updating `created_by` or `id` fails with `42501 IMMUTABLE_COLUMN_UPDATE`.

### Test 9: Unrelated User Isolation Across Shared & Group Tables
- **Action:** Using `JWT_C`, attempt `SELECT`, `INSERT`, `UPDATE`, and `DELETE` on `shared_colleges`, `shared_college_progress`, `votes`, `groups`, `group_members`, `group_colleges`, `group_college_progress`, and `group_college_votes` targeting Account A/B's records.
- **Expected:** All `SELECT` queries return `[]`; all mutations are rejected by RLS (`42501`).

### Test 10: Cross-User Impersonation Blocked on Shared & Group Progress/Votes
- **Action:** Using `JWT_B` (valid member of Group Alpha and connection with A), attempt to `INSERT` or `UPDATE` rows in `shared_college_progress`, `votes`, `group_college_progress`, and `group_college_votes` with `user_id = "<A_id>"`.
- **Expected:** Rejected by RLS (`auth.uid() = user_id` enforced on `INSERT`, `UPDATE`, and `DELETE`).

### Test 11: Immutable Ownership & Parent Reference Triggers
- **Action:** Using legitimate owner tokens (`JWT_A` / `JWT_B`), send `PATCH` requests attempting to mutate locked columns:
  - `profiles`: `id`, `friend_code`
  - `connections`: `id`, `user1_id`, `user2_id`, `requested_by`
  - `private_colleges`: `id`, `user_id`
  - `shared_colleges`: `id`, `connection_id`, `added_by`
  - `shared_college_progress`: `shared_college_id`, `user_id`
  - `votes`: `shared_college_id`, `user_id`
  - `group_colleges`: `id`, `group_id`, `added_by`
  - `group_college_progress`: `group_college_id`, `user_id`
  - `group_college_votes`: `group_college_id`, `user_id`
- **Expected:** Every trigger-protected attempt fails with `IMMUTABLE_COLUMN_UPDATE` (`42501`), while `group_members` has no `UPDATE` RLS policy so `PATCH` on `group_members` (`group_id`, `user_id`, `role`, `joined_at`) modifies 0 rows. Mutable updates attempting to alter `created_at` silently retain `OLD.created_at`.

### Test 12: `group_members` Role Escalation & Unauthorized Join Blocked
- **Action:**
  1. Using `JWT_B`, `INSERT` into `group_members` with `role = 'owner'` for another group, or `PATCH` own row in Group Alpha to `role = 'owner'`.
  2. Using `JWT_C`, `INSERT` directly into `group_members` for `group_id_A`.
- **Expected:** Rejected by RLS (`role = 'member'` and `false` UPDATE policy). Only `join_group_by_code(code_input)` allows joining a group.

### Test 13: Removed Group Member Cannot Read or Mutate Group Data
- **Action:** Remove Account B from `group_members` for Group Alpha (via SQL / admin). Then as Account B:
  1. Refresh `GroupDetailView` in the app.
  2. Using `JWT_B`, attempt `SELECT`/`INSERT`/`UPDATE`/`DELETE` on `group_colleges`, `group_college_progress`, and `group_college_votes`.
- **Expected:**
  - All direct DB queries return `[]` or fail RLS (`is_group_member` check required on all operations).
  - App UI displays **"You are no longer a member of this group."** and disables Add, Edit, Delete, Interest, and Vote controls.

### Test 14: `is_group_member` Privacy Guard
- **Action:**
  1. Using `JWT_C` (not a member of Group Alpha), call `POST /rest/v1/rpc/is_group_member` with `{"_group_id": "<group_id_A>", "_user_id": "<A_id>"}`.
  2. Using `JWT_B` (member of Group Alpha), call the same RPC with `_user_id = "<A_id>"`.
- **Expected:**
  - Account C receives `false` (cannot probe membership of unrelated users).
  - Account B receives `true` (same-group RLS evaluation continues working).

### Test 15: Auth/Profile Hygiene (`get_email_for_username`, `check_username_available`, Email Scrubbing)
- **Action:**
  1. Call `POST /rest/v1/rpc/get_email_for_username` with `anon` or `authenticated`.
  2. Call `check_username_available` with `""`, `"   "`, `"<A_existing_username>"` (as `anon` vs as `JWT_A`), and mixed-case variants.
  3. Inspect `profiles.display_name` for any legacy or newly signed-up accounts without usernames.
- **Expected:**
  - `get_email_for_username` does not exist (`404` / `PGRST202`).
  - `check_username_available("")` returns `false`; `check_username_available(A_username)` returns `false` for `anon`/`B`, and `true` for `A` (allowing case-change rename).
  - `profiles.display_name` contains no `@` email addresses; default fallback is `'ourUnis User'`.

---

## Part 2 — Legitimate End-to-End App Workflows & Client Reliability

1. **Backfill Check:** Verify pre-existing `connections` rows migrated cleanly to `status = 'accepted'` and remain visible under **Connections** with functional **Shared Colleges**.
2. **Reciprocal Request Auto-Accept:** If B sends a friend request to A, and A enters B's friend code in `AddFriendSheet`, `request_connection_by_friend_code` transitions the row directly to `accepted`.
3. **Private Colleges:** Create, edit (including requirements & notes), delete (confirm sheet stays open if offline/error), and verify `MyCollegesView` loads only the signed-in user's colleges.
4. **Sharing Toggle Recovery:** Turn airplane mode / Wi-Fi off, toggle **Share My Colleges with Friends** in `ProfileView` -> verify toggle reverts visually to its saved value and displays an error message.
5. **Username Check Reliability:** Turn network off during Signup or Username Rename -> verify error blocks submission instead of silently ignoring failed availability checks.
6. **Shared Colleges Concurrency & Rollback:**
   - Open `SharedCollegesView`, tap an interest icon, and immediately open `EditMyProgressSheet` to save status/notes -> verify both status/notes and interest level persist without overwriting each other.
   - Toggle interest icon off (`nil`) -> verify `interest_level` clears in DB and persists across refresh.
7. **Groups Concurrency & Vote Rollback:**
   - In `GroupDetailView`, toggle interest on a college and update status/notes via `EditGroupProgressSheet` -> verify neither field clobbers the other.
   - Vote on College 1 and College 2; simulate failure on College 2 -> verify only College 2's vote rolls back while College 1's vote remains intact.
8. **Member Breakdown & Profiles:** Verify `ViewGroupMembersSheet` and `ViewGroupInterestProgressSheet` display member names/usernames properly with zero friend codes or email addresses exposed.
