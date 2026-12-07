import SwiftUI
import Supabase

// MARK: - Date Formatting Helpers for Shared Colleges

private nonisolated final class CachedSharedDateFormatter: @unchecked Sendable {
    private let formatter: DateFormatter
    private let lock = NSLock()
    
    init() {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        self.formatter = df
    }
    
    func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
    
    func date(from str: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return formatter.date(from: str)
    }
}

nonisolated enum SharedCollegeDateHelper {
    private static let sharedFormatter = CachedSharedDateFormatter()
    
    static func format(_ date: Date) -> String {
        sharedFormatter.string(from: date)
    }
    
    static func parse(_ str: String) -> Date? {
        sharedFormatter.date(from: str)
    }
}

// MARK: - SharedCollege Extensions

extension SharedCollege {
    var displayName: String {
        let parts = name.components(separatedBy: "|||")
        return parts.first?.trimmingCharacters(in: .whitespaces) ?? name
    }
    
    var appOpenDate: Date? {
        let parts = name.components(separatedBy: "|||")
        for part in parts.dropFirst() {
            if part.hasPrefix("open:") {
                let dateStr = String(part.dropFirst(5))
                return SharedCollegeDateHelper.parse(dateStr)
            }
        }
        return nil
    }
    
    var appDeadline: Date? {
        let parts = name.components(separatedBy: "|||")
        for part in parts.dropFirst() {
            if part.hasPrefix("deadline:") {
                let dateStr = String(part.dropFirst(9))
                return SharedCollegeDateHelper.parse(dateStr)
            }
        }
        return nil
    }
    
    static func formatName(title: String, openDate: Date?, deadline: Date?) -> String {
        var result = title.trimmingCharacters(in: .whitespaces)
        if let openDate = openDate {
            result += "|||open:\(SharedCollegeDateHelper.format(openDate))"
        }
        if let deadline = deadline {
            result += "|||deadline:\(SharedCollegeDateHelper.format(deadline))"
        }
        return result
    }
}

// MARK: - SharedCollegeProgress Extensions

extension SharedCollegeProgress {
    var status: String {
        guard let appStatus = appStatus else { return "Not Started" }
        let parts = appStatus.components(separatedBy: "||||")
        let s = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
        return s.isEmpty ? "Not Started" : s
    }
    
    var notes: String? {
        guard let appStatus = appStatus else { return nil }
        let parts = appStatus.components(separatedBy: "||||")
        if parts.count > 1 {
            let n = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? nil : n
        }
        return nil
    }
    
    static func formatPayload(status: String, notes: String?) -> String {
        let trimmedStatus = status.trimmingCharacters(in: .whitespaces)
        guard let notes = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty else {
            return trimmedStatus
        }
        return "\(trimmedStatus)||||\(notes)"
    }
}

// MARK: - Friend Colleges Service (Data Foundation for Connected User's Shared Colleges)

enum FriendCollegesError: LocalizedError, Equatable {
    case notConnected
    case sharingDisabled
    case friendNotFound
    
    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "You are not connected with this user."
        case .sharingDisabled:
            return "This user has not enabled college sharing."
        case .friendNotFound:
            return "User profile not found."
        }
    }
}

enum FriendCollegesService {
    /// Fetches scoped peer profile information via `get_peer_profiles` RPC.
    static func fetchFriendProfile(friendId: UUID) async throws -> ConnectedProfile {
        let peers: [PeerProfile] = try await SupabaseManager.client
            .rpc("get_peer_profiles", params: ["target_ids": [friendId]])
            .execute()
            .value
        
        guard let peer = peers.first else {
            throw FriendCollegesError.friendNotFound
        }
        return ConnectedProfile(from: peer)
    }
    
    /// Fetches approved, non-sensitive private college metadata via `get_friend_shared_colleges` RPC.
    /// Notes and requirements are never returned by the database RPC.
    static func fetchSharedColleges(for friendId: UUID) async throws -> [SharedFriendCollege] {
        do {
            let colleges: [SharedFriendCollege] = try await SupabaseManager.client
                .rpc("get_friend_shared_colleges", params: ["friend_uuid": friendId])
                .execute()
                .value
            return colleges
        } catch {
            let msg = error.localizedDescription.uppercased()
            if msg.contains("NOT_CONNECTED") {
                throw FriendCollegesError.notConnected
            }
            if msg.contains("SHARING_DISABLED") {
                throw FriendCollegesError.sharingDisabled
            }
            if msg.contains("FRIEND_NOT_FOUND") {
                throw FriendCollegesError.friendNotFound
            }
            throw error
        }
    }
}

// MARK: - Groups Service (Data Access Layer for Groups, Group Colleges, Progress & Votes)

enum GroupsServiceError: LocalizedError, Equatable {
    case notAuthenticated
    case groupNotFound
    case invalidJoinCode
    case missingId
    case deleteNotAllowed
    case voteDeleteNotAllowed
    case progressDeleteNotAllowed
    
    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "You must be signed in to perform this action."
        case .groupNotFound:
            return "Group not found."
        case .invalidJoinCode:
            return "Invalid group join code. Please check the code and try again."
        case .missingId:
            return "Item ID is missing."
        case .deleteNotAllowed:
            return "You do not have permission to remove this college, or it was already removed."
        case .voteDeleteNotAllowed:
            return "Your vote could not be removed. You may no longer be a member of this group."
        case .progressDeleteNotAllowed:
            return "Your progress entry could not be removed. You may no longer be a member of this group."
        }
    }
}

enum GroupsService {
    /// Helper to get current authenticated user's ID
    static func currentUserId() async throws -> UUID {
        if let session = try? await SupabaseManager.client.auth.session, !session.isExpired {
            return session.user.id
        }
        let user = try await SupabaseManager.client.auth.user()
        return user.id
    }
    
    // MARK: 1. Create a Group
    /// Creates a group. Relies on database trigger `on_group_created` to automatically insert
    /// the creator's `group_members` row with role "owner".
    static func createGroup(name: String) async throws -> Group {
        let userId = try await currentUserId()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        
        let inserted: Group = try await SupabaseManager.client
            .from("groups")
            .insert(GroupInsertPayload(name: trimmedName, created_by: userId))
            .select()
            .single()
            .execute()
            .value
        
        return inserted
    }
    
    // MARK: 2. Join a Group by Join Code
    /// Calls the secure database RPC `join_group_by_code(code_input)`
    static func joinGroupByCode(_ code: String) async throws -> UUID {
        _ = try await currentUserId()
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        
        let groupId: UUID = try await SupabaseManager.client
            .rpc("join_group_by_code", params: ["code_input": trimmedCode])
            .execute()
            .value
        
        return groupId
    }
    
    // MARK: 3. Fetch Groups Current User Belongs To
    static func fetchMyGroups() async throws -> [Group] {
        try await fetchMyGroupsWithMemberships().groups
    }
    
    static func fetchMyGroupsWithMemberships() async throws -> (groups: [Group], memberships: [UUID: GroupMember]) {
        let userId = try await currentUserId()
        
        // 1. Fetch group memberships for the current user in one query
        let memberships: [GroupMember] = try await SupabaseManager.client
            .from("group_members")
            .select()
            .eq("user_id", value: userId)
            .execute()
            .value
        
        guard !memberships.isEmpty else {
            return ([], [:])
        }
        
        var membershipMap: [UUID: GroupMember] = [:]
        membershipMap.reserveCapacity(memberships.count)
        for membership in memberships {
            membershipMap[membership.groupId] = membership
        }
        let groupIds = Array(membershipMap.keys)
        
        // 2. Fetch the corresponding groups
        let groups: [Group] = try await SupabaseManager.client
            .from("groups")
            .select()
            .in("id", values: groupIds)
            .order("created_at", ascending: false)
            .execute()
            .value
        
        return (groups, membershipMap)
    }
    
    /// Fetches a single group row so mutable fields like `join_code` and `name` stay current.
    static func fetchGroup(groupId: UUID) async throws -> Group? {
        let groups: [Group] = try await SupabaseManager.client
            .from("groups")
            .select()
            .eq("id", value: groupId)
            .limit(1)
            .execute()
            .value
        return groups.first
    }
    
    // MARK: 4. Fetch Members of a Group
    static func fetchGroupMembers(groupId: UUID) async throws -> [GroupMember] {
        let members: [GroupMember] = try await SupabaseManager.client
            .from("group_members")
            .select()
            .eq("group_id", value: groupId)
            .order("joined_at", ascending: true)
            .execute()
            .value
        return members
    }
    
    /// Fetches scoped peer profiles for already-fetched group members via `get_peer_profiles` RPC.
    static func fetchGroupMemberProfiles(for members: [GroupMember]) async throws -> [PeerProfile] {
        let userIds = Array(Set(members.map(\.userId)))
        guard !userIds.isEmpty else { return [] }
        
        let profiles: [PeerProfile] = try await SupabaseManager.client
            .rpc("get_peer_profiles", params: ["target_ids": userIds])
            .execute()
            .value
        return profiles
    }
    
    /// Fetches scoped peer profiles for members of a group via `get_peer_profiles` RPC.
    static func fetchGroupMemberProfiles(groupId: UUID) async throws -> [PeerProfile] {
        let members = try await fetchGroupMembers(groupId: groupId)
        return try await fetchGroupMemberProfiles(for: members)
    }
    
    // MARK: 5. Fetch Group Colleges
    static func fetchGroupColleges(groupId: UUID) async throws -> [GroupCollege] {
        let colleges: [GroupCollege] = try await SupabaseManager.client
            .from("group_colleges")
            .select()
            .eq("group_id", value: groupId)
            .order("created_at", ascending: false)
            .execute()
            .value
        return colleges
    }
    
    // MARK: 6. Add a College to a Group
    static func addGroupCollege(
        groupId: UUID,
        name: String,
        appOpenDate: Date? = nil,
        appDeadline: Date? = nil
    ) async throws -> GroupCollege {
        let userId = try await currentUserId()
        let college = GroupCollege(
            groupId: groupId,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            appOpenDate: appOpenDate,
            appDeadline: appDeadline,
            addedBy: userId
        )
        
        let inserted: GroupCollege = try await SupabaseManager.client
            .from("group_colleges")
            .insert(college)
            .select()
            .single()
            .execute()
            .value
        
        return inserted
    }
    
    // MARK: 7. Update a Group College (Mutable fields only)
    static func updateGroupCollege(_ college: GroupCollege) async throws -> GroupCollege {
        guard let id = college.id else {
            throw GroupsServiceError.missingId
        }
        
        let payload = GroupCollegeMutableUpdate(
            name: college.name.trimmingCharacters(in: .whitespacesAndNewlines),
            appOpenDate: college.appOpenDate,
            appDeadline: college.appDeadline
        )
        
        let updated: GroupCollege = try await SupabaseManager.client
            .from("group_colleges")
            .update(payload)
            .eq("id", value: id)
            .select()
            .single()
            .execute()
            .value
        
        return updated
    }
    
    // MARK: 8. Delete a Group College
    static func deleteGroupCollege(id: UUID) async throws {
        let deletedRows: [GroupCollege] = try await SupabaseManager.client
            .from("group_colleges")
            .delete()
            .eq("id", value: id)
            .select()
            .execute()
            .value
        
        guard !deletedRows.isEmpty else {
            throw GroupsServiceError.deleteNotAllowed
        }
    }
    
    // MARK: 9. Fetch Group College Progress for a College
    /// Fetches all members' progress/interest entries for a given group college.
    static func fetchProgressForCollege(groupCollegeId: UUID) async throws -> [GroupCollegeProgress] {
        let progress: [GroupCollegeProgress] = try await SupabaseManager.client
            .from("group_college_progress")
            .select()
            .eq("group_college_id", value: groupCollegeId)
            .execute()
            .value
        return progress
    }
    
    /// Fetches all group college progress entries for multiple group colleges.
    static func fetchProgressForColleges(collegeIds: [UUID]) async throws -> [GroupCollegeProgress] {
        guard !collegeIds.isEmpty else { return [] }
        let progress: [GroupCollegeProgress] = try await SupabaseManager.client
            .from("group_college_progress")
            .select()
            .in("group_college_id", values: collegeIds)
            .execute()
            .value
        return progress
    }
    
    // MARK: 10. Save / Update Current User's Own Group College Progress
    /// Updates only the user's interest level without clobbering existing status or notes.
    static func saveMyInterest(
        groupCollegeId: UUID,
        interestLevel: Int?
    ) async throws -> GroupCollegeProgress {
        let userId = try await currentUserId()
        let now = Date()
        let interestPayload = GroupInterestUpdatePayload(interestLevel: interestLevel, updatedAt: now)
        
        let updatedRows: [GroupCollegeProgress] = try await SupabaseManager.client
            .from("group_college_progress")
            .update(interestPayload)
            .eq("group_college_id", value: groupCollegeId)
            .eq("user_id", value: userId)
            .select()
            .execute()
            .value
        
        if let updated = updatedRows.first {
            return updated
        }
        
        let newRow = GroupCollegeProgress(
            groupCollegeId: groupCollegeId,
            userId: userId,
            appStatus: "Not Started",
            notes: nil,
            interestLevel: interestLevel,
            updatedAt: now
        )
        
        do {
            let inserted: GroupCollegeProgress = try await SupabaseManager.client
                .from("group_college_progress")
                .insert(newRow)
                .select()
                .single()
                .execute()
                .value
            return inserted
        } catch {
            // Handle concurrent insert race cleanly without wiping app_status/notes
            let retryRows: [GroupCollegeProgress] = try await SupabaseManager.client
                .from("group_college_progress")
                .update(interestPayload)
                .eq("group_college_id", value: groupCollegeId)
                .eq("user_id", value: userId)
                .select()
                .execute()
                .value
            if let retried = retryRows.first {
                return retried
            }
            throw error
        }
    }
    
    /// Updates only status and notes without clobbering existing interest level.
    static func saveMyProgressDetails(
        groupCollegeId: UUID,
        appStatus: String,
        notes: String?
    ) async throws -> GroupCollegeProgress {
        let userId = try await currentUserId()
        let now = Date()
        let statusPayload = GroupStatusNotesUpdatePayload(
            appStatus: appStatus,
            notes: notes,
            updatedAt: now
        )
        
        let updatedRows: [GroupCollegeProgress] = try await SupabaseManager.client
            .from("group_college_progress")
            .update(statusPayload)
            .eq("group_college_id", value: groupCollegeId)
            .eq("user_id", value: userId)
            .select()
            .execute()
            .value
        
        if let updated = updatedRows.first {
            return updated
        }
        
        let newRow = GroupCollegeProgress(
            groupCollegeId: groupCollegeId,
            userId: userId,
            appStatus: appStatus,
            notes: notes,
            interestLevel: nil,
            updatedAt: now
        )
        
        do {
            let inserted: GroupCollegeProgress = try await SupabaseManager.client
                .from("group_college_progress")
                .insert(newRow)
                .select()
                .single()
                .execute()
                .value
            return inserted
        } catch {
            let retryRows: [GroupCollegeProgress] = try await SupabaseManager.client
                .from("group_college_progress")
                .update(statusPayload)
                .eq("group_college_id", value: groupCollegeId)
                .eq("user_id", value: userId)
                .select()
                .execute()
                .value
            if let retried = retryRows.first {
                return retried
            }
            throw error
        }
    }
    
    /// Preserves existing application status if `appStatus` is omitted (nil).
    static func saveMyProgress(
        groupCollegeId: UUID,
        appStatus: String? = nil,
        notes: String? = nil,
        interestLevel: Int? = nil
    ) async throws -> GroupCollegeProgress {
        if appStatus == nil && notes == nil {
            return try await saveMyInterest(groupCollegeId: groupCollegeId, interestLevel: interestLevel)
        }
        if let status = appStatus, interestLevel == nil {
            return try await saveMyProgressDetails(groupCollegeId: groupCollegeId, appStatus: status, notes: notes)
        }
        let userId = try await currentUserId()
        let now = Date()
        
        // Preserve existing status if caller omitted appStatus
        let effectiveStatus: String
        if let providedStatus = appStatus {
            effectiveStatus = providedStatus
        } else {
            let existing: [GroupCollegeProgress] = try await SupabaseManager.client
                .from("group_college_progress")
                .select()
                .eq("group_college_id", value: groupCollegeId)
                .eq("user_id", value: userId)
                .limit(1)
                .execute()
                .value
            effectiveStatus = existing.first?.appStatus ?? "Not Started"
        }
        
        let progress = GroupCollegeProgress(
            groupCollegeId: groupCollegeId,
            userId: userId,
            appStatus: effectiveStatus,
            notes: notes,
            interestLevel: interestLevel,
            updatedAt: now
        )
        
        let upserted: GroupCollegeProgress = try await SupabaseManager.client
            .from("group_college_progress")
            .upsert(progress, onConflict: "group_college_id,user_id")
            .select()
            .single()
            .execute()
            .value
        
        return upserted
    }
    
    // MARK: 11. Delete Current User's Own Group College Progress
    static func deleteMyProgress(groupCollegeId: UUID) async throws {
        let userId = try await currentUserId()
        let deletedRows: [GroupCollegeProgress] = try await SupabaseManager.client
            .from("group_college_progress")
            .delete()
            .eq("group_college_id", value: groupCollegeId)
            .eq("user_id", value: userId)
            .select()
            .execute()
            .value
        
        guard !deletedRows.isEmpty else {
            throw GroupsServiceError.progressDeleteNotAllowed
        }
    }
    
    // MARK: 12. Fetch Group Votes for a College
    static func fetchVotesForCollege(groupCollegeId: UUID) async throws -> [GroupCollegeVote] {
        let votes: [GroupCollegeVote] = try await SupabaseManager.client
            .from("group_college_votes")
            .select()
            .eq("group_college_id", value: groupCollegeId)
            .execute()
            .value
        return votes
    }
    
    /// Fetches all votes for multiple group colleges.
    static func fetchVotesForColleges(collegeIds: [UUID]) async throws -> [GroupCollegeVote] {
        guard !collegeIds.isEmpty else { return [] }
        let votes: [GroupCollegeVote] = try await SupabaseManager.client
            .from("group_college_votes")
            .select()
            .in("group_college_id", values: collegeIds)
            .execute()
            .value
        return votes
    }
    
    // MARK: 13. Create / Update Current User's Vote
    /// Sets user's vote (-1, 0, or 1) on a group college.
    static func saveMyVote(groupCollegeId: UUID, voteValue: Int) async throws -> GroupCollegeVote {
        let userId = try await currentUserId()
        let clampedVote = max(-1, min(1, voteValue))
        let vote = GroupCollegeVote(
            groupCollegeId: groupCollegeId,
            userId: userId,
            voteValue: clampedVote,
            createdAt: Date()
        )
        
        let upserted: GroupCollegeVote = try await SupabaseManager.client
            .from("group_college_votes")
            .upsert(vote, onConflict: "group_college_id,user_id")
            .select()
            .single()
            .execute()
            .value
        
        return upserted
    }
    
    // MARK: 14. Delete Current User's Vote
    static func deleteMyVote(groupCollegeId: UUID) async throws {
        let userId = try await currentUserId()
        let deletedRows: [GroupCollegeVote] = try await SupabaseManager.client
            .from("group_college_votes")
            .delete()
            .eq("group_college_id", value: groupCollegeId)
            .eq("user_id", value: userId)
            .select()
            .execute()
            .value
        
        guard !deletedRows.isEmpty else {
            throw GroupsServiceError.voteDeleteNotAllowed
        }
    }
}

private nonisolated struct GroupInsertPayload: Encodable, Sendable {
    let name: String
    let created_by: UUID
}

private nonisolated struct GroupCollegeMutableUpdate: Encodable, Sendable {
    let name: String
    let appOpenDate: Date?
    let appDeadline: Date?
    
    enum CodingKeys: String, CodingKey {
        case name
        case appOpenDate = "app_open_date"
        case appDeadline = "app_deadline"
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        if let appOpenDate {
            try container.encode(SharedCollegeDateHelper.format(appOpenDate), forKey: .appOpenDate)
        } else {
            try container.encodeNil(forKey: .appOpenDate)
        }
        if let appDeadline {
            try container.encode(SharedCollegeDateHelper.format(appDeadline), forKey: .appDeadline)
        } else {
            try container.encodeNil(forKey: .appDeadline)
        }
    }
}

private nonisolated struct GroupInterestUpdatePayload: Encodable, Sendable {
    let interestLevel: Int?
    let updatedAt: Date
    
    enum CodingKeys: String, CodingKey {
        case interestLevel = "interest_level"
        case updatedAt = "updated_at"
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let interestLevel {
            try container.encode(interestLevel, forKey: .interestLevel)
        } else {
            try container.encodeNil(forKey: .interestLevel)
        }
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

private nonisolated struct GroupStatusNotesUpdatePayload: Encodable, Sendable {
    let appStatus: String
    let notes: String?
    let updatedAt: Date
    
    enum CodingKeys: String, CodingKey {
        case appStatus = "app_status"
        case notes
        case updatedAt = "updated_at"
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(appStatus, forKey: .appStatus)
        if let notes {
            try container.encode(notes, forKey: .notes)
        } else {
            try container.encodeNil(forKey: .notes)
        }
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

private nonisolated struct ConnectionAcceptPayload: Encodable, Sendable {
    let status: String
}

// MARK: - Connections View

private enum ConnectionsSubViewDestination: Identifiable, Hashable {
    case connection(Connection)
    case group(Group, userRole: String)
    
    var id: String {
        switch self {
        case .connection(let conn):
            return "conn-\(conn.id?.uuidString ?? "\(conn.user1Id.uuidString)-\(conn.user2Id.uuidString)")"
        case .group(let grp, _):
            return "group-\(grp.id?.uuidString ?? grp.joinCode)"
        }
    }
}

struct ConnectionsView: View {
    @State private var connections: [Connection] = []
    @State private var friendProfiles: [UUID: PeerProfile] = [:]
    @State private var resolvedUserId: UUID?
    @State private var isLoading = false
    @State private var connectionsErrorMessage: String?
    @State private var actionInFlightIds: Set<UUID> = []
    @State private var showingAddFriendSheet = false
    
    // Groups state
    @State private var groups: [Group] = []
    @State private var groupMemberships: [UUID: GroupMember] = [:]
    @State private var isLoadingGroups = false
    @State private var groupsErrorMessage: String?
    @State private var showingCreateGroupSheet = false
    @State private var showingJoinGroupSheet = false
    
    // In-pane detail navigation state (avoids macOS NavigationStack hoisting toolbar across HSplitView divider)
    @State private var activeDestination: ConnectionsSubViewDestination? = nil
    
    private var myId: UUID? {
        AuthViewModel.shared.currentProfile?.id
            ?? resolvedUserId
            ?? SupabaseManager.client.auth.currentUser?.id
    }
    
    private var acceptedConnections: [Connection] {
        connections.filter { $0.isAccepted }
    }
    
    private var incomingRequests: [Connection] {
        guard let uid = myId else { return [] }
        return connections.filter { $0.isPending && $0.requestedBy != nil && $0.requestedBy != uid }
    }
    
    private var outgoingRequests: [Connection] {
        guard let uid = myId else { return [] }
        return connections.filter { $0.isPending && $0.requestedBy == uid }
    }
    
    var body: some View {
        SwiftUI.Group {
            if let destination = activeDestination {
                switch destination {
                case .connection(let conn):
                    SharedCollegesView(connection: conn) {
                        withAnimation(AppMotion.quick) {
                            activeDestination = nil
                        }
                    }
                    .id(destination.id)
                case .group(let grp, let role):
                    GroupDetailView(group: grp, userRole: role) {
                        withAnimation(AppMotion.quick) {
                            activeDestination = nil
                        }
                    }
                    .id(destination.id)
                }
            } else {
                connectionsRootView
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .task {
            async let connectionsTask: Void = fetchConnections()
            async let groupsTask: Void = fetchGroups()
            _ = await (connectionsTask, groupsTask)
        }
        .sheet(isPresented: $showingAddFriendSheet) {
            AddFriendSheet {
                await fetchConnections()
            }
        }
        .sheet(isPresented: $showingCreateGroupSheet) {
            CreateGroupSheet { newGroup in
                await MainActor.run {
                    groups.insert(newGroup, at: 0)
                }
                await fetchGroups()
            }
        }
        .sheet(isPresented: $showingJoinGroupSheet) {
            JoinGroupSheet {
                await fetchGroups()
            }
        }
    }
    
    private var connectionsRootView: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: "Shared Colleges") {
                Button {
                    Task {
                        async let connectionsTask: Void = fetchConnections()
                        async let groupsTask: Void = fetchGroups()
                        _ = await (connectionsTask, groupsTask)
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading || isLoadingGroups)
            }
            
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                // Section 1: Your Friend Code (isolated observer so profile fetch updates don't re-render the full list)
                ConnectionsFriendCodeSection()
                
                // Section 2: Connections
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center) {
                        HStack(spacing: 8) {
                            Image(systemName: "person.fill")
                                .font(.title3)
                                .foregroundColor(AppThemeManager.shared.selectedColor)
                            Text("Connections")
                                .font(.title3)
                                .fontWeight(.semibold)
                        }
                        
                        Spacer()
                        
                        Button {
                            showingAddFriendSheet = true
                        } label: {
                            Label("Add Friend", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                    
                    if let connectionsErrorMessage {
                        Text(connectionsErrorMessage)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                    
                    if !incomingRequests.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Incoming Requests")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.secondary)
                            
                            ForEach(incomingRequests) { req in
                                HStack(spacing: 12) {
                                    Image(systemName: "person.badge.plus")
                                        .font(.title3)
                                        .foregroundColor(AppThemeManager.shared.selectedColor)
                                    
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(friendDisplayName(for: req))
                                            .font(.headline)
                                            .foregroundColor(.primary)
                                        Text("Wants to connect with you")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    
                                    Spacer()
                                    
                                    let reqId = req.id ?? UUID()
                                    let isBusy = actionInFlightIds.contains(reqId)
                                    
                                    Button("Decline") {
                                        Task { await deleteConnection(req) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(isBusy)
                                    
                                    Button("Accept") {
                                        Task { await acceptConnection(req) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(isBusy)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
                                .cornerRadius(8)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(AppThemeManager.shared.selectedColor.opacity(0.3), lineWidth: 1)
                                )
                            }
                        }
                    }
                    
                    if !outgoingRequests.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Sent Requests")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundColor(.secondary)
                            
                            ForEach(outgoingRequests) { req in
                                HStack(spacing: 12) {
                                    Image(systemName: "clock")
                                        .font(.title3)
                                        .foregroundColor(.secondary)
                                    
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(friendDisplayName(for: req))
                                            .font(.headline)
                                            .foregroundColor(.primary)
                                        Text("Pending acceptance")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    
                                    Spacer()
                                    
                                    let reqId = req.id ?? UUID()
                                    Button("Cancel Request") {
                                        Task { await deleteConnection(req) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(actionInFlightIds.contains(reqId))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Color(NSColor.windowBackgroundColor).opacity(0.5))
                                .cornerRadius(8)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                                )
                            }
                        }
                    }
                    
                    if acceptedConnections.isEmpty && !isLoading {
                        Text(incomingRequests.isEmpty && outgoingRequests.isEmpty
                             ? "No connections yet. Add a friend using their Friend Code to start sharing colleges."
                             : "No accepted connections yet.")
                            .foregroundColor(.secondary)
                            .font(.subheadline)
                            .padding(.vertical, 8)
                    } else if !acceptedConnections.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(acceptedConnections) { conn in
                                Button {
                                    withAnimation(AppMotion.quick) {
                                        activeDestination = .connection(conn)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "person.circle.fill")
                                            .font(.title2)
                                            .foregroundColor(AppThemeManager.shared.selectedColor)
                                        
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(friendDisplayName(for: conn))
                                                .font(.headline)
                                                .foregroundColor(.primary)
                                        }
                                        
                                        Spacer()
                                        
                                        Text("View Shared Colleges")
                                            .font(.caption)
                                            .fontWeight(.medium)
                                            .foregroundColor(.secondary)
                                        
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundColor(.secondary.opacity(0.6))
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
                                    .cornerRadius(8)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Remove Connection", role: .destructive) {
                                        Task { await deleteConnection(conn) }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Section 4: Groups
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .center) {
                        HStack(spacing: 8) {
                            Image(systemName: "person.2.circle.fill")
                                .font(.title3)
                                .foregroundColor(AppThemeManager.shared.selectedColor)
                            Text("Groups")
                                .font(.title3)
                                .fontWeight(.semibold)
                        }
                        
                        Spacer()
                        
                        HStack(spacing: 10) {
                            Button {
                                showingJoinGroupSheet = true
                            } label: {
                                Label("Join Group", systemImage: "arrow.right.circle")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            
                            Button {
                                showingCreateGroupSheet = true
                            } label: {
                                Label("Create Group", systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        }
                    }
                    
                    if let groupsErrorMessage {
                        Text(groupsErrorMessage)
                            .foregroundColor(.red)
                            .font(.caption)
                    }
                    
                    if isLoadingGroups && groups.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading groups...")
                                .foregroundColor(.secondary)
                                .font(.subheadline)
                        }
                        .padding(.vertical, 8)
                    } else if groups.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No groups yet.")
                                .font(.headline)
                                .foregroundColor(.primary)
                            Text("Create a group to collaborate with friends, or join an existing group with a join code.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(groups) { grp in
                                Button {
                                    withAnimation(AppMotion.quick) {
                                        activeDestination = .group(grp, userRole: userRole(for: grp))
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "person.2.circle.fill")
                                            .font(.title2)
                                            .foregroundColor(AppThemeManager.shared.selectedColor)
                                        
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 8) {
                                                Text(grp.name)
                                                    .font(.headline)
                                                    .foregroundColor(.primary)
                                                
                                                Text(userRole(for: grp))
                                                    .font(.caption2)
                                                    .fontWeight(.semibold)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(AppThemeManager.shared.selectedColor.opacity(0.12))
                                                    .foregroundColor(AppThemeManager.shared.selectedColor)
                                                    .cornerRadius(4)
                                            }
                                            
                                            Text("Code: \(grp.joinCode)")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                        
                                        Spacer()
                                        
                                        Text("View Group Colleges")
                                            .font(.caption)
                                            .fontWeight(.medium)
                                            .foregroundColor(.secondary)
                                        
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundColor(.secondary.opacity(0.6))
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
                                    .cornerRadius(8)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    
    private func resolveCurrentUserId() async -> UUID? {
        if let existing = myId {
            return existing
        }
        if let user = try? await SupabaseManager.client.auth.user() {
            await MainActor.run {
                self.resolvedUserId = user.id
            }
            return user.id
        }
        return nil
    }
    
    private func userRole(for group: Group) -> String {
        if let uid = myId, group.createdBy == uid {
            return "Owner"
        }
        if let gId = group.id, let membership = groupMemberships[gId] {
            return membership.role.capitalized
        }
        return "Member"
    }
    
    private func fetchGroups() async {
        isLoadingGroups = true
        groupsErrorMessage = nil
        do {
            let result = try await GroupsService.fetchMyGroupsWithMemberships()
            
            await MainActor.run {
                self.groups = result.groups
                self.groupMemberships = result.memberships
                self.isLoadingGroups = false
            }
        } catch {
            await MainActor.run {
                self.groupsErrorMessage = "Failed to load groups: \(error.localizedDescription)"
                self.isLoadingGroups = false
            }
        }
    }
    
    private func friendProfile(for conn: Connection) -> PeerProfile? {
        guard let uid = myId else { return nil }
        let friendId = conn.user1Id == uid ? conn.user2Id : conn.user1Id
        return friendProfiles[friendId]
    }
    
    private func friendDisplayName(for conn: Connection) -> String {
        if let profile = friendProfile(for: conn) {
            if let username = profile.username, !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "@\(username)"
            }
            if let name = profile.displayName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.contains("@") {
                return name
            }
        }
        return "Connected Friend"
    }
    
    private func acceptConnection(_ conn: Connection) async {
        guard let cid = conn.id else { return }
        actionInFlightIds.insert(cid)
        connectionsErrorMessage = nil
        defer { actionInFlightIds.remove(cid) }
        
        do {
            let updated: Connection = try await SupabaseManager.client
                .from("connections")
                .update(ConnectionAcceptPayload(status: "accepted"))
                .eq("id", value: cid)
                .select()
                .single()
                .execute()
                .value
            
            await MainActor.run {
                if let idx = connections.firstIndex(where: { $0.id == cid }) {
                    connections[idx] = updated
                }
            }
            await fetchConnections()
        } catch {
            await MainActor.run {
                connectionsErrorMessage = "Failed to accept request: \(error.localizedDescription)"
            }
        }
    }
    
    private func deleteConnection(_ conn: Connection) async {
        guard let cid = conn.id else { return }
        actionInFlightIds.insert(cid)
        connectionsErrorMessage = nil
        defer { actionInFlightIds.remove(cid) }
        
        do {
            let deletedRows: [Connection] = try await SupabaseManager.client
                .from("connections")
                .delete()
                .eq("id", value: cid)
                .select()
                .execute()
                .value
            
            await MainActor.run {
                connections.removeAll { $0.id == cid }
            }
            if deletedRows.isEmpty {
                await fetchConnections()
            }
        } catch {
            await MainActor.run {
                connectionsErrorMessage = "Failed to update connection: \(error.localizedDescription)"
            }
        }
    }
    
    private func fetchConnections() async {
        isLoading = true
        connectionsErrorMessage = nil
        do {
            guard let uid = await resolveCurrentUserId() else {
                throw NSError(
                    domain: "Connections",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "Unable to verify your signed-in account."]
                )
            }
            
            let fetchedConnections: [Connection] = try await SupabaseManager.client
                .from("connections")
                .select()
                .or("user1_id.eq.\(uid.uuidString),user2_id.eq.\(uid.uuidString)")
                .order("created_at", ascending: false)
                .execute()
                .value
            
            let friendIds = Array(Set(fetchedConnections.map { c in
                c.user1Id == uid ? c.user2Id : c.user1Id
            }))
            
            var updatedProfiles: [UUID: PeerProfile] = [:]
            if !friendIds.isEmpty {
                let profiles: [PeerProfile] = try await SupabaseManager.client
                    .rpc("get_peer_profiles", params: ["target_ids": friendIds])
                    .execute()
                    .value
                for p in profiles {
                    updatedProfiles[p.id] = p
                }
            }
            
            await MainActor.run {
                self.connections = fetchedConnections
                self.friendProfiles = updatedProfiles
            }
        } catch {
            print("Error fetching connections: \(error)")
            await MainActor.run {
                self.connectionsErrorMessage = "Failed to load connections: \(error.localizedDescription)"
            }
        }
        isLoading = false
    }
}

private struct ConnectionsFriendCodeSection: View {
    var authVM = AuthViewModel.shared
    
    var body: some View {
        FriendCodeCardView(
            friendCode: authVM.currentProfile?.friendCode ?? "",
            isFetchingProfile: authVM.isFetchingProfile,
            profileErrorMessage: authVM.profileErrorMessage,
            onRetry: {
                Task { await authVM.fetchProfile() }
            }
        )
    }
}

private struct FriendCodeCardView: View {
    let friendCode: String
    let isFetchingProfile: Bool
    let profileErrorMessage: String?
    let onRetry: () -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "person.2.circle")
                    .font(.title3)
                    .foregroundColor(AppThemeManager.shared.selectedColor)
                Text("Connect with Friends")
                    .font(.title3)
                    .fontWeight(.semibold)
            }
            
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Your Friend Code")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    if !friendCode.isEmpty {
                        Text(friendCode)
                            .font(.system(.title2, design: .monospaced))
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                    } else if isFetchingProfile {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading...")
                                .font(.body)
                                .foregroundColor(.secondary)
                        }
                    } else if let profileErrorMessage {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(profileErrorMessage)
                                .font(.caption)
                                .foregroundColor(.red)
                            Button("Retry", action: onRetry)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    } else {
                        Text("Unavailable")
                            .font(.body)
                            .foregroundColor(.secondary)
                    }
                    Text("Share this code with your college buddy so they can connect with you.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                
                Spacer()
                
                CopyCodeButton(textToCopy: friendCode, idleTitle: "Copy Code")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
        )
    }
}

// MARK: - Add Friend Sheet

struct AddFriendSheet: View {
    @Environment(\.dismiss) private var dismiss
    var onConnected: () async -> Void
    
    @State private var friendCode = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    
    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Text("Add Friend")
                    .font(.title3)
                    .fontWeight(.semibold)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.title3)
                }
                .buttonStyle(.plain)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                Text("Enter your friend's 8-character Friend Code to connect and share colleges.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                TextField("Friend Code (e.g. 8a9b2c3d)", text: $friendCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.body)
            }
            
            if let errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            
            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .disabled(isSubmitting)
                
                Spacer()
                
                Button {
                    Task { await handleAddFriend() }
                } label: {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Add Friend")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(friendCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(width: 420)
    }
    
    private func handleAddFriend() async {
        isSubmitting = true
        errorMessage = nil
        let trimmedCode = friendCode.trimmingCharacters(in: .whitespacesAndNewlines)
        
        do {
            let rows: [Connection] = try await SupabaseManager.client
                .rpc("request_connection_by_friend_code", params: ["code_input": trimmedCode])
                .execute()
                .value
            
            guard rows.first != nil else {
                await MainActor.run {
                    self.errorMessage = "Couldn't send connection request. Please try again."
                    self.isSubmitting = false
                }
                return
            }
            
            await onConnected()
            await MainActor.run {
                self.isSubmitting = false
                dismiss()
            }
        } catch {
            let raw = error.localizedDescription.uppercased()
            let friendly: String
            if raw.contains("SELF_CONNECTION_NOT_ALLOWED") {
                friendly = "You cannot connect with your own friend code."
            } else if raw.contains("ALREADY_CONNECTED") {
                friendly = "You are already connected with this user."
            } else if raw.contains("INVALID_FRIEND_CODE") {
                friendly = "Couldn't add friend. Check the friend code and try again."
            } else {
                friendly = "Couldn't send friend request: \(error.localizedDescription)"
            }
            await MainActor.run {
                self.errorMessage = friendly
                self.isSubmitting = false
            }
        }
    }
}

// MARK: - Create Group Sheet

struct CreateGroupSheet: View {
    @Environment(\.dismiss) private var dismiss
    var onCreated: (Group) async -> Void
    
    @State private var groupName = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var createdGroup: Group?
    
    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Text(createdGroup == nil ? "Create a New Group" : "Group Created!")
                    .font(.title3)
                    .fontWeight(.semibold)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.title3)
                }
                .buttonStyle(.plain)
            }
            
            if let group = createdGroup {
                // Success screen with Join Code
                VStack(spacing: 16) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 44))
                        .foregroundColor(.green)
                    
                    Text(group.name)
                        .font(.headline)
                    
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Group Join Code")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        HStack {
                            Text(group.joinCode)
                                .font(.system(.title3, design: .monospaced))
                                .fontWeight(.bold)
                                .textSelection(.enabled)
                            
                            Spacer()
                            
                            CopyCodeButton(
                                textToCopy: group.joinCode,
                                idleTitle: "Copy Code",
                                controlSize: .small
                            )
                        }
                        .padding(10)
                        .background(Color(NSColor.textBackgroundColor))
                        .cornerRadius(6)
                    }
                    .frame(maxWidth: .infinity)
                    
                    Text("Share this join code with your friends so they can join this group.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    
                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.top, 8)
                }
                .padding(.vertical, 8)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Group Name")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    TextField("e.g. Stanford Dream Team, Ivy League Study Group", text: $groupName)
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                }
                
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundColor(.red)
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                
                HStack {
                    Button("Cancel") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSubmitting)
                    
                    Spacer()
                    
                    Button {
                        Task { await handleCreate() }
                    } label: {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Create")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }
                .padding(.top, 8)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
    
    private func handleCreate() async {
        isSubmitting = true
        errorMessage = nil
        do {
            let newGroup = try await GroupsService.createGroup(name: groupName)
            await onCreated(newGroup)
            await MainActor.run {
                self.createdGroup = newGroup
                self.isSubmitting = false
            }
        } catch {
            await MainActor.run {
                self.errorMessage = "Failed to create group: \(error.localizedDescription)"
                self.isSubmitting = false
            }
        }
    }
}

// MARK: - Join Group Sheet

struct JoinGroupSheet: View {
    @Environment(\.dismiss) private var dismiss
    var onJoined: () async -> Void
    
    @State private var joinCode = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    
    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Text("Join a Group")
                    .font(.title3)
                    .fontWeight(.semibold)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .font(.title3)
                }
                .buttonStyle(.plain)
            }
            
            VStack(alignment: .leading, spacing: 8) {
                Text("Enter the 8-character join code provided by the group creator.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                TextField("Join Code (e.g. 8a9b2c3d)", text: $joinCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.body)
            }
            
            if let errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            
            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .disabled(isSubmitting)
                
                Spacer()
                
                Button {
                    Task { await handleJoin() }
                } label: {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Join")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(width: 420)
    }
    
    private func handleJoin() async {
        isSubmitting = true
        errorMessage = nil
        do {
            _ = try await GroupsService.joinGroupByCode(joinCode)
            await onJoined()
            await MainActor.run {
                self.isSubmitting = false
                dismiss()
            }
        } catch {
            await MainActor.run {
                self.errorMessage = "Failed to join group. Please check the code and try again."
                self.isSubmitting = false
            }
        }
    }
}

// MARK: - Group Detail View (Group Shared Colleges Screen)

struct GroupDetailView: View {
    var userRole: String = "Member"
    var onBack: (() -> Void)? = nil
    
    @State private var group: Group
    @State private var groupColleges: [GroupCollege] = []
    @State private var progressList: [GroupCollegeProgress] = []
    @State private var votesList: [GroupCollegeVote] = []
    @State private var groupMembers: [GroupMember] = []
    @State private var memberProfiles: [PeerProfile] = []
    @State private var myColleges: [PrivateCollege] = []
    
    @State private var showingAddCollegeSheet = false
    @State private var showingGroupMembersSheet = false
    @State private var editingCollegeForProgress: GroupCollege?
    @State private var viewingCollegeForGroupProgress: GroupCollege?
    @State private var collegeToDelete: GroupCollege?
    @State private var showingDeleteConfirm = false
    @State private var isLoading = false
    @State private var isRemovedFromGroup = false
    @State private var errorMessage: String?
    @State private var progressByCollegeId: [UUID: [GroupCollegeProgress]] = [:]
    @State private var votesByCollegeId: [UUID: [GroupCollegeVote]] = [:]
    
    // Concurrency / optimistic version tracking
    @State private var interestVersions: [UUID: Int] = [:]
    @State private var voteVersions: [UUID: Int] = [:]
    @State private var isVoteInFlight: [UUID: Bool] = [:]
    
    @State private var resolvedUserId: UUID?
    
    init(group: Group, userRole: String = "Member", onBack: (() -> Void)? = nil) {
        self.userRole = userRole
        self.onBack = onBack
        _group = State(initialValue: group)
    }
    
    var myId: UUID? {
        AuthViewModel.shared.currentProfile?.id
            ?? resolvedUserId
            ?? SupabaseManager.client.auth.currentUser?.id
    }
    
    var body: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: group.name, backTitle: "Shared Colleges", backButtonSize: .large, onBack: onBack) {
                HStack(spacing: 8) {
                    DetailHeaderCircleButton(
                        title: "Refresh",
                        systemImage: "arrow.clockwise",
                        isDisabled: isLoading,
                        controlSize: .large
                    ) {
                        Task { await fetchAllGroupData() }
                    }
                    
                    DetailHeaderCircleButton(
                        title: "Add College",
                        systemImage: "plus",
                        isProminent: true,
                        isDisabled: isRemovedFromGroup,
                        controlSize: .large
                    ) {
                        showingAddCollegeSheet = true
                    }
                }
            }
            
            // Group Header Card with Join Code
            HStack(spacing: 12) {
                Image(systemName: "person.2.circle.fill")
                    .font(.title2)
                    .foregroundColor(AppThemeManager.shared.selectedColor)
                
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(group.name)
                            .font(.headline)
                            .foregroundColor(.primary)
                        
                        Text(userRole)
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppThemeManager.shared.selectedColor.opacity(0.12))
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                            .clipShape(Capsule())
                    }
                    
                    HStack(spacing: 6) {
                        Text("Join Code:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text(group.joinCode)
                            .font(.system(.caption, design: .monospaced))
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                        
                        CopyCodeButton(
                            textToCopy: group.joinCode,
                            idleTitle: "Copy",
                            controlSize: .mini,
                            font: .system(size: 10)
                        )
                    }
                }
                
                Spacer()
                
                Button {
                    showingGroupMembersSheet = true
                } label: {
                    Label("View Group Members", systemImage: "person.2")
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("View all members in \(group.name)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.8))
            .overlay(
                Rectangle()
                    .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
            )
            
            if let errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Dismiss") {
                        self.errorMessage = nil
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.blue)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
            }
            
            if groupColleges.isEmpty && !isLoading {
                VStack(spacing: 16) {
                    Image(systemName: "building.columns")
                        .font(.system(size: 50))
                        .foregroundColor(.secondary)
                    Text("No Group Colleges Yet")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("Colleges added here are shared with everyone in \(group.name). Group members can track application opening dates and deadlines together.")
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 480)
                    
                    Button {
                        showingAddCollegeSheet = true
                    } label: {
                        Label("Add College to Group", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isRemovedFromGroup)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List {
                    let todayStart = Calendar.current.startOfDay(for: Date())
                    ForEach(groupColleges) { college in
                        GroupCollegeCardView(
                            college: college,
                            myProgress: getMyProgress(for: college),
                            allProgressForCollege: getAllProgress(for: college),
                            votesForCollege: getVotes(for: college),
                            myVoteValue: getMyVoteValue(for: college),
                            todayStart: todayStart,
                            isVoteDisabled: isRemovedFromGroup || isVoteInFlight[college.id ?? UUID()] == true,
                            isReadOnly: isRemovedFromGroup,
                            canDelete: canDeleteGroupCollege(college),
                            onSelectMyInterest: { col, level in
                                setMyInterestOptimistic(for: col, interestLevel: level)
                            },
                            onEditMyProgress: { col in
                                editingCollegeForProgress = col
                            },
                            onViewGroupInterest: { col in
                                viewingCollegeForGroupProgress = col
                            },
                            onVote: { col, requestedVote in
                                handleVoteOptimistic(for: col, targetVote: requestedVote)
                            },
                            onDelete: { col in
                                collegeToDelete = col
                                showingDeleteConfirm = true
                            }
                        )
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .task {
            async let groupDataTask: Void = fetchAllGroupData()
            async let privateCollegesTask: Void = fetchMyPrivateColleges()
            _ = await (groupDataTask, privateCollegesTask)
        }
        .sheet(isPresented: $showingAddCollegeSheet) {
            AddGroupCollegeSheet(
                groupName: group.name,
                availablePrivateColleges: myColleges,
                onAdd: { name, openDate, deadline in
                    try await addGroupCollege(name: name, openDate: openDate, deadline: deadline)
                }
            )
        }
        .sheet(item: $editingCollegeForProgress) { col in
            let prog = getMyProgress(for: col)
            EditGroupProgressSheet(
                collegeName: col.name,
                initialStatus: prog?.appStatus ?? "Not Started",
                initialNotes: prog?.notes ?? ""
            ) { newStatus, newNotes in
                try await saveMyProgress(for: col, status: newStatus, notes: newNotes)
            }
        }
        .sheet(item: $viewingCollegeForGroupProgress) { col in
            ViewGroupInterestProgressSheet(
                collegeName: col.name,
                members: groupMembers,
                profiles: memberProfiles,
                progressList: getAllProgress(for: col)
            )
        }
        .sheet(isPresented: $showingGroupMembersSheet) {
            ViewGroupMembersSheet(
                group: group,
                members: groupMembers,
                profiles: memberProfiles
            )
        }
        .confirmationDialog(
            "Remove \(collegeToDelete?.name ?? "College") from Group?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove from Group", role: .destructive) {
                if let toDelete = collegeToDelete {
                    Task { await deleteGroupCollege(toDelete) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove this college from the shared group list for all members of \(group.name).")
        }
    }
    
    // MARK: - Data Operations
    
    private func resolveCurrentUserId() async throws -> UUID {
        if let existing = myId {
            return existing
        }
        let uid = try await GroupsService.currentUserId()
        await MainActor.run {
            self.resolvedUserId = uid
        }
        return uid
    }
    
    private func fetchAllGroupData() async {
        guard let gid = group.id else {
            await MainActor.run {
                self.errorMessage = "Group ID is missing."
            }
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let currentUid = try? await resolveCurrentUserId()
            
            // Phase 1: Fetch group metadata, colleges, and members concurrently
            async let groupTask = GroupsService.fetchGroup(groupId: gid)
            async let collegesTask = GroupsService.fetchGroupColleges(groupId: gid)
            async let membersTask = GroupsService.fetchGroupMembers(groupId: gid)
            
            let (fetchedGroup, fetchedColleges, fetchedMembers) = try await (groupTask, collegesTask, membersTask)
            let collegeIds = fetchedColleges.compactMap(\.id)
            
            // Phase 2: Fetch member profiles (reusing fetchedMembers), progress, and votes concurrently
            async let profilesTask = GroupsService.fetchGroupMemberProfiles(for: fetchedMembers)
            async let progressTask = GroupsService.fetchProgressForColleges(collegeIds: collegeIds)
            async let votesTask = GroupsService.fetchVotesForColleges(collegeIds: collegeIds)
            
            let (fetchedProfiles, fetchedProgress, fetchedVotes) = try await (profilesTask, progressTask, votesTask)
            
            let removed = currentUid.map { uid in
                !fetchedMembers.contains(where: { $0.userId == uid })
            } ?? false
            let indexedProgress = Dictionary(grouping: fetchedProgress, by: \.groupCollegeId)
            let indexedVotes = Dictionary(grouping: fetchedVotes, by: \.groupCollegeId)
            
            await MainActor.run {
                if let fetchedGroup {
                    self.group = fetchedGroup
                }
                self.groupColleges = fetchedColleges
                self.groupMembers = fetchedMembers
                self.memberProfiles = fetchedProfiles
                self.progressList = fetchedProgress
                self.votesList = fetchedVotes
                self.progressByCollegeId = indexedProgress
                self.votesByCollegeId = indexedVotes
                self.isRemovedFromGroup = removed
                if removed {
                    self.errorMessage = "You are no longer a member of this group."
                }
                self.isLoading = false
            }
        } catch {
            await MainActor.run {
                self.errorMessage = "Failed to load group data: \(error.localizedDescription)"
                self.isLoading = false
            }
        }
    }
    
    private func fetchMyPrivateColleges() async {
        do {
            let uid = try await resolveCurrentUserId()
            let priv: [PrivateCollege] = try await SupabaseManager.client
                .from("private_colleges")
                .select()
                .eq("user_id", value: uid)
                .order("name", ascending: true)
                .execute()
                .value
            await MainActor.run {
                self.myColleges = priv
            }
        } catch {
            print("Error fetching private colleges: \(error)")
        }
    }
    
    private func addGroupCollege(name: String, openDate: Date?, deadline: Date?) async throws {
        guard let gid = group.id else {
            throw GroupsServiceError.missingId
        }
        let inserted = try await GroupsService.addGroupCollege(
            groupId: gid,
            name: name,
            appOpenDate: openDate,
            appDeadline: deadline
        )
        await MainActor.run {
            withAnimation(AppMotion.quick) {
                self.groupColleges.insert(inserted, at: 0)
            }
        }
    }
    
    private func canDeleteGroupCollege(_ college: GroupCollege) -> Bool {
        guard !isRemovedFromGroup, let uid = myId else { return false }
        return group.createdBy == uid || college.addedBy == uid
    }
    
    private func deleteGroupCollege(_ college: GroupCollege) async {
        guard let id = college.id else {
            await MainActor.run {
                self.errorMessage = "Failed to remove college: missing ID."
            }
            return
        }
        guard canDeleteGroupCollege(college) else {
            await MainActor.run {
                self.errorMessage = GroupsServiceError.deleteNotAllowed.errorDescription
            }
            return
        }
        
        let previousIndex = groupColleges.firstIndex(where: { $0.id == id })
        let removedProgress = progressByCollegeId[id] ?? []
        let removedVotes = votesByCollegeId[id] ?? []
        
        // Optimistic UI removal for instant feedback
        await MainActor.run {
            self.errorMessage = nil
            withAnimation(AppMotion.quick) {
                self.groupColleges.removeAll(where: { $0.id == id })
                self.progressList.removeAll(where: { $0.groupCollegeId == id })
                self.votesList.removeAll(where: { $0.groupCollegeId == id })
                self.rebuildProgressIndex()
                self.rebuildVotesIndex()
            }
        }
        
        do {
            try await GroupsService.deleteGroupCollege(id: id)
        } catch {
            // Rollback local state if the DB rejected the delete or affected 0 rows
            await MainActor.run {
                withAnimation(AppMotion.quick) {
                    if !self.groupColleges.contains(where: { $0.id == id }) {
                        let restoreIndex = min(previousIndex ?? 0, self.groupColleges.count)
                        self.groupColleges.insert(college, at: restoreIndex)
                    }
                    for prog in removedProgress where !self.progressList.contains(where: { $0.groupCollegeId == prog.groupCollegeId && $0.userId == prog.userId }) {
                        self.progressList.append(prog)
                    }
                    for vote in removedVotes where !self.votesList.contains(where: { $0.groupCollegeId == vote.groupCollegeId && $0.userId == vote.userId }) {
                        self.votesList.append(vote)
                    }
                    self.rebuildProgressIndex()
                    self.rebuildVotesIndex()
                }
                self.errorMessage = "Failed to remove college: \(error.localizedDescription)"
            }
        }
    }
    
    private func rebuildProgressIndex() {
        progressByCollegeId = Dictionary(grouping: progressList, by: \.groupCollegeId)
    }
    
    private func rebuildVotesIndex() {
        votesByCollegeId = Dictionary(grouping: votesList, by: \.groupCollegeId)
    }
    
    private func getMyProgress(for college: GroupCollege) -> GroupCollegeProgress? {
        guard let cid = college.id, let uid = myId else { return nil }
        return progressByCollegeId[cid]?.first(where: { $0.userId == uid })
    }
    
    private func getAllProgress(for college: GroupCollege) -> [GroupCollegeProgress] {
        guard let cid = college.id else { return [] }
        return progressByCollegeId[cid] ?? []
    }
    
    private func getVotes(for college: GroupCollege) -> [GroupCollegeVote] {
        guard let cid = college.id else { return [] }
        return votesByCollegeId[cid] ?? []
    }
    
    private func getMyVoteValue(for college: GroupCollege) -> Int? {
        guard let cid = college.id, let uid = myId else { return nil }
        return votesByCollegeId[cid]?.first(where: { $0.userId == uid })?.voteValue
    }
    
    private func setMyInterestOptimistic(for college: GroupCollege, interestLevel: Int) {
        guard !isRemovedFromGroup else {
            self.errorMessage = "You are no longer a member of this group."
            return
        }
        guard let cid = college.id, let uid = myId else {
            self.errorMessage = "Unable to update interest right now."
            return
        }
        
        // Track request version for race condition protection
        let nextVersion = (interestVersions[cid] ?? 0) + 1
        interestVersions[cid] = nextVersion
        
        let previousProg = getMyProgress(for: college)
        let previousInterestLevel = previousProg?.interestLevel
        let previousUpdatedAt = previousProg?.updatedAt
        let hadRow = (previousProg != nil)
        let optimisticTimestamp = Date()
        let newLevel: Int? = (previousInterestLevel == interestLevel) ? nil : interestLevel
        
        // 1. Optimistically update ONLY interestLevel in local progressList immediately
        if let idx = self.progressList.firstIndex(where: { $0.groupCollegeId == cid && $0.userId == uid }) {
            self.progressList[idx].interestLevel = newLevel
            self.progressList[idx].updatedAt = optimisticTimestamp
        } else {
            let optimisticProg = GroupCollegeProgress(
                groupCollegeId: cid,
                userId: uid,
                appStatus: "Not Started",
                notes: nil,
                interestLevel: newLevel,
                updatedAt: optimisticTimestamp
            )
            self.progressList.append(optimisticProg)
        }
        self.rebuildProgressIndex()
        
        // 2. Perform Supabase request updating ONLY interest_level
        Task {
            do {
                let updated = try await GroupsService.saveMyInterest(
                    groupCollegeId: cid,
                    interestLevel: newLevel
                )
                await MainActor.run {
                    if self.interestVersions[cid] == nextVersion {
                        if let idx = self.progressList.firstIndex(where: { $0.groupCollegeId == cid && $0.userId == uid }) {
                            self.progressList[idx].interestLevel = updated.interestLevel
                            self.progressList[idx].updatedAt = updated.updatedAt
                        } else {
                            self.progressList.append(updated)
                        }
                        self.rebuildProgressIndex()
                    }
                }
            } catch {
                await MainActor.run {
                    if self.interestVersions[cid] == nextVersion {
                        if let idx = self.progressList.firstIndex(where: { $0.groupCollegeId == cid && $0.userId == uid }) {
                            let untouchedByProgressSheet =
                                self.progressList[idx].updatedAt == optimisticTimestamp
                                && self.progressList[idx].appStatus == "Not Started"
                                && self.progressList[idx].notes == nil
                            
                            if !hadRow && untouchedByProgressSheet {
                                self.progressList.remove(at: idx)
                            } else {
                                // Roll back ONLY interestLevel so concurrent status/notes updates are preserved
                                self.progressList[idx].interestLevel = previousInterestLevel
                                self.progressList[idx].updatedAt = previousUpdatedAt
                            }
                        }
                        self.rebuildProgressIndex()
                        self.errorMessage = "Couldn't update your interest: \(error.localizedDescription)"
                    }
                }
            }
        }
    }
    
    private func saveMyProgress(for college: GroupCollege, status: String, notes: String?) async throws {
        guard !isRemovedFromGroup else {
            throw NSError(domain: "GroupDetailView", code: 403, userInfo: [NSLocalizedDescriptionKey: "You are no longer a member of this group."])
        }
        guard let cid = college.id else {
            throw GroupsServiceError.missingId
        }
        
        let updated = try await GroupsService.saveMyProgressDetails(
            groupCollegeId: cid,
            appStatus: status,
            notes: notes
        )
        await MainActor.run {
            if let idx = self.progressList.firstIndex(where: { $0.groupCollegeId == cid && $0.userId == updated.userId }) {
                self.progressList[idx].appStatus = updated.appStatus
                self.progressList[idx].notes = updated.notes
                self.progressList[idx].updatedAt = updated.updatedAt
            } else {
                self.progressList.append(updated)
            }
            self.rebuildProgressIndex()
        }
    }
    
    private func handleVoteOptimistic(for college: GroupCollege, targetVote: Int) {
        guard !isRemovedFromGroup else {
            self.errorMessage = "You are no longer a member of this group."
            return
        }
        guard let cid = college.id, let uid = myId else {
            self.errorMessage = "Unable to update your vote right now."
            return
        }
        
        // Guard against double taps while request is being processed
        guard isVoteInFlight[cid] != true else { return }
        isVoteInFlight[cid] = true
        
        let nextVersion = (voteVersions[cid] ?? 0) + 1
        voteVersions[cid] = nextVersion
        
        let previousVoteForCollege = votesByCollegeId[cid]?.first(where: { $0.userId == uid })
        let currentVote = previousVoteForCollege?.voteValue
        
        // 1. Optimistically update local votesList for this college & user only
        if currentVote == targetVote {
            self.votesList.removeAll(where: { $0.groupCollegeId == cid && $0.userId == uid })
        } else {
            let optimisticVote = GroupCollegeVote(
                groupCollegeId: cid,
                userId: uid,
                voteValue: targetVote,
                createdAt: Date()
            )
            if let idx = self.votesList.firstIndex(where: { $0.groupCollegeId == cid && $0.userId == uid }) {
                self.votesList[idx] = optimisticVote
            } else {
                self.votesList.append(optimisticVote)
            }
        }
        self.rebuildVotesIndex()
        
        // 2. Perform Supabase request asynchronously
        Task {
            do {
                if currentVote == targetVote {
                    try await GroupsService.deleteMyVote(groupCollegeId: cid)
                    await MainActor.run {
                        self.isVoteInFlight[cid] = false
                        if self.voteVersions[cid] == nextVersion {
                            self.votesList.removeAll(where: { $0.groupCollegeId == cid && $0.userId == uid })
                            self.rebuildVotesIndex()
                        }
                    }
                } else {
                    let upserted = try await GroupsService.saveMyVote(groupCollegeId: cid, voteValue: targetVote)
                    await MainActor.run {
                        self.isVoteInFlight[cid] = false
                        if self.voteVersions[cid] == nextVersion {
                            if let idx = self.votesList.firstIndex(where: { $0.groupCollegeId == cid && $0.userId == uid }) {
                                self.votesList[idx] = upserted
                            } else {
                                self.votesList.append(upserted)
                            }
                            self.rebuildVotesIndex()
                        }
                    }
                }
            } catch {
                let shouldRefreshGroupState: Bool = {
                    if let serviceError = error as? GroupsServiceError, serviceError == .voteDeleteNotAllowed {
                        return true
                    }
                    let msg = error.localizedDescription.lowercased()
                    return msg.contains("42501") || msg.contains("row-level security") || msg.contains("permission denied")
                }()
                await MainActor.run {
                    self.isVoteInFlight[cid] = false
                    if self.voteVersions[cid] == nextVersion {
                        // Roll back ONLY this college's vote for this user so concurrent votes on other colleges remain intact
                        self.votesList.removeAll(where: { $0.groupCollegeId == cid && $0.userId == uid })
                        if let previousVoteForCollege {
                            self.votesList.append(previousVoteForCollege)
                        }
                        self.rebuildVotesIndex()
                        self.errorMessage = "Couldn't update your vote: \(error.localizedDescription)"
                    }
                }
                if shouldRefreshGroupState {
                    await fetchAllGroupData()
                }
            }
        }
    }
}

// MARK: - Group College Card View (Visually & Structurally Matching SharedCollegeCardView)

struct GroupCollegeCardView: View {
    let college: GroupCollege
    let myProgress: GroupCollegeProgress?
    let allProgressForCollege: [GroupCollegeProgress]
    let votesForCollege: [GroupCollegeVote]
    let myVoteValue: Int?
    var todayStart: Date = Calendar.current.startOfDay(for: Date())
    var isVoteDisabled: Bool = false
    var isReadOnly: Bool = false
    var canDelete: Bool = false
    
    var onSelectMyInterest: (GroupCollege, Int) -> Void
    var onEditMyProgress: (GroupCollege) -> Void
    var onViewGroupInterest: (GroupCollege) -> Void
    var onVote: (GroupCollege, Int) -> Void
    var onDelete: (GroupCollege) -> Void
    
    // Upvote and Downvote calculation
    var upvoteCount: Int {
        votesForCollege.filter { $0.voteValue == 1 }.count
    }
    
    var downvoteCount: Int {
        votesForCollege.filter { $0.voteValue == -1 }.count
    }
    
    // Group Interest Counts calculated from group_college_progress
    var interestedCount: Int {
        allProgressForCollege.filter { $0.interestLevel == 2 }.count
    }
    
    var maybeCount: Int {
        allProgressForCollege.filter { $0.interestLevel == 1 }.count
    }
    
    var notInterestedCount: Int {
        allProgressForCollege.filter { $0.interestLevel == 0 }.count
    }
    
    var hasAnyInterest: Bool {
        (interestedCount + maybeCount + notInterestedCount) > 0
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // TOP ROW: College Name & Shared Dates & Votes & Delete button
            HStack(alignment: .center, spacing: 18) {
                // College Name
                Text(college.name)
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                    .frame(minWidth: 200, maxWidth: 320, alignment: .leading)
                    .lineLimit(2)
                
                Divider()
                    .frame(height: 20)
                    .opacity(0.4)
                
                // Shared Dates Section
                HStack(spacing: 20) {
                    // Application Opening Date
                    HStack(spacing: 6) {
                        Image(systemName: "calendar.badge.clock")
                            .foregroundColor(.blue)
                            .font(.subheadline)
                            .frame(width: 16)
                        if let openDate = college.appOpenDate {
                            Text("Opens: \(openDate, format: .dateTime.month(.abbreviated).day().year())")
                                .font(.subheadline)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                            Text("• \(openDateSupplementary(openDate))")
                                .font(.caption)
                                .foregroundColor(openDateColor(openDate))
                        } else {
                            Text("Opens: Not specified")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    // Application Deadline
                    HStack(spacing: 6) {
                        Image(systemName: "calendar")
                            .foregroundColor(college.appDeadline.map { isOverdue($0) ? .red : .primary } ?? .secondary.opacity(0.5))
                            .font(.subheadline)
                            .frame(width: 16)
                        if let deadline = college.appDeadline {
                            Text("Deadline: \(deadline, format: .dateTime.month(.abbreviated).day().year())")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundColor(isOverdue(deadline) ? .red : .primary)
                            Text("• \(deadlineSupplementary(deadline))")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(deadlineColor(deadline))
                        } else {
                            Text("Deadline: Not specified")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                
                Spacer()
                
                // Compact Upvotes / Downvotes Controls
                HStack(spacing: 5) {
                    // Upvote Button
                    Button {
                        onVote(college, 1)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: myVoteValue == 1 ? "arrow.up.circle.fill" : "arrow.up.circle")
                                .font(.system(size: 14, weight: myVoteValue == 1 ? .bold : .medium))
                            Text("\(upvoteCount)")
                                .font(.system(size: 11, weight: myVoteValue == 1 ? .bold : .medium))
                        }
                        .frame(minWidth: 44, minHeight: 26)
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(myVoteValue == 1 ? Color.blue.opacity(0.18) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(myVoteValue == 1 ? Color.blue.opacity(0.7) : Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .foregroundColor(myVoteValue == 1 ? .blue : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(isVoteDisabled)
                    .help(myVoteValue == 1 ? "Remove upvote" : "Upvote this college")
                    
                    // Downvote Button
                    Button {
                        onVote(college, -1)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: myVoteValue == -1 ? "arrow.down.circle.fill" : "arrow.down.circle")
                                .font(.system(size: 14, weight: myVoteValue == -1 ? .bold : .medium))
                            Text("\(downvoteCount)")
                                .font(.system(size: 11, weight: myVoteValue == -1 ? .bold : .medium))
                        }
                        .frame(minWidth: 44, minHeight: 26)
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(myVoteValue == -1 ? Color.red.opacity(0.18) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(myVoteValue == -1 ? Color.red.opacity(0.7) : Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .foregroundColor(myVoteValue == -1 ? .red : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(isVoteDisabled)
                    .help(myVoteValue == -1 ? "Remove downvote" : "Downvote this college")
                }
                
                if canDelete {
                    // Remove Button
                    Button {
                        onDelete(college)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .disabled(isReadOnly)
                    .help("Remove from group")
                }
            }
            
            Divider()
                .opacity(0.3)
            
            // BOTTOM ROW: Personal Progress & Group Interest / Progress
            HStack(alignment: .top, spacing: 20) {
                // YOU Section (Status, Notes, Interactive Interest Selector)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("You:")
                            .font(.subheadline)
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                        
                        ProgressBadge(status: myProgress?.appStatus ?? "Not Started")
                        
                        Button {
                            onEditMyProgress(college)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pencil")
                                    .font(.system(size: 10))
                                Text("Edit")
                                    .font(.caption2)
                                    .fontWeight(.medium)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .frame(minHeight: 24)
                            .background(Color.secondary.opacity(0.12))
                            .cornerRadius(5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                        .disabled(isReadOnly)
                        .help("Update your status and notes")
                    }
                    
                    if let notes = myProgress?.notes, !notes.isEmpty {
                        Text("Notes: \(notes)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    } else {
                        Text("No notes added")
                            .font(.caption)
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                    
                    // You: Personal Interest Selector (Interactive)
                    HStack(spacing: 6) {
                        Text("Interest:")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        
                        PersonalInterestSelectorView(
                            interestLevel: myProgress?.interestLevel,
                            isInteractive: !isReadOnly,
                            onSelect: { level in
                                onSelectMyInterest(college, level)
                            }
                        )
                    }
                    .padding(.top, 2)
                }
                .frame(minWidth: 330, maxWidth: 440, alignment: .leading)
                
                Divider()
                    .frame(height: 58)
                    .opacity(0.3)
                
                // GROUP Section (Group Interest Preview & View Group Interest Action)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("Group:")
                            .font(.subheadline)
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                        
                        Button {
                            onViewGroupInterest(college)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "person.2")
                                    .font(.system(size: 9))
                                Text("View Group Interest & Progress")
                                    .font(.caption2)
                                    .fontWeight(.medium)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppThemeManager.shared.selectedColor.opacity(0.12))
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                            .cornerRadius(4)
                        }
                        .buttonStyle(.plain)
                        .help("View member breakdown for this college")
                    }
                    
                    Text("\(allProgressForCollege.count) member\(allProgressForCollege.count == 1 ? "" : "s") tracking")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.8))
                    
                    // Group: Interest Preview (Compact Counts using Exact Same FaceIconView icons)
                    HStack(spacing: 6) {
                        Text("Interest:")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        
                        if hasAnyInterest {
                            HStack(spacing: 8) {
                                // Green Interested
                                HStack(spacing: 3) {
                                    FaceIconView(level: 2, isSelected: true)
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(.green)
                                    Text("\(interestedCount)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(.primary)
                                }
                                
                                // Yellow Maybe
                                HStack(spacing: 3) {
                                    FaceIconView(level: 1, isSelected: true)
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(.yellow)
                                    Text("\(maybeCount)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(.primary)
                                }
                                
                                // Red Not Interested
                                HStack(spacing: 3) {
                                    FaceIconView(level: 0, isSelected: true)
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(.red)
                                    Text("\(notInterestedCount)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundColor(.primary)
                                }
                            }
                        } else {
                            Text("No interest selected yet")
                                .font(.caption)
                                .italic()
                                .foregroundColor(.secondary.opacity(0.7))
                                .padding(.vertical, 2)
                        }
                    }
                    .padding(.top, 2)
                }
                .frame(minWidth: 290, maxWidth: 440, alignment: .leading)
                
                Spacer()
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.55))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.36), lineWidth: 1.25)
        )
    }
    
    // Helpers for dates
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < todayStart
    }
    
    private func deadlineSupplementary(_ deadline: Date) -> String {
        let calendar = Calendar.current
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let components = calendar.dateComponents([.day], from: todayStart, to: startOfDeadline)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "Overdue by \(abs(days)) day\(abs(days) == 1 ? "" : "s")"
        } else if days == 0 {
            return "Due today"
        } else if days == 1 {
            return "Due tomorrow"
        } else {
            return "\(days) days remaining"
        }
    }
    
    private func deadlineColor(_ deadline: Date) -> Color {
        let calendar = Calendar.current
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let days = calendar.dateComponents([.day], from: todayStart, to: startOfDeadline).day ?? 0
        if days < 0 {
            return .red
        } else if days <= 3 {
            return .orange
        } else {
            return .secondary
        }
    }
    
    private func openDateSupplementary(_ openDate: Date) -> String {
        let calendar = Calendar.current
        let startOfOpen = calendar.startOfDay(for: openDate)
        let components = calendar.dateComponents([.day], from: todayStart, to: startOfOpen)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "Opened \(abs(days)) day\(abs(days) == 1 ? "" : "s") ago"
        } else if days == 0 {
            return "Opens today"
        } else if days == 1 {
            return "Opens tomorrow"
        } else {
            return "Opens in \(days) days"
        }
    }
    
    private func openDateColor(_ openDate: Date) -> Color {
        let calendar = Calendar.current
        let startOfOpen = calendar.startOfDay(for: openDate)
        let days = calendar.dateComponents([.day], from: todayStart, to: startOfOpen).day ?? 0
        if days <= 0 {
            return .green
        } else {
            return .secondary
        }
    }
}

// MARK: - Edit Group Progress Sheet (For Current User on a Group College)

struct EditGroupProgressSheet: View {
    let collegeName: String
    let initialStatus: String
    let initialNotes: String
    var onSave: (String, String?) async throws -> Void
    
    @State private var status: String
    @State private var notes: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss
    
    init(collegeName: String, initialStatus: String, initialNotes: String, onSave: @escaping (String, String?) async throws -> Void) {
        self.collegeName = collegeName
        self.initialStatus = initialStatus
        self.initialNotes = initialNotes
        self.onSave = onSave
        _status = State(initialValue: initialStatus)
        _notes = State(initialValue: initialNotes)
    }
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.callout)
                    }
                }
                
                Section {
                    Text("Updating your personal progress for **\(collegeName)**. Group members will see your status in the group interest breakdown.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                
                Section("Your Application Progress") {
                    Picker("Status", selection: $status) {
                        ForEach(CollegeProgressStatus.allCases) { s in
                            Text(s.rawValue).tag(s.rawValue)
                        }
                    }
                }
                
                Section("Your Personal Notes") {
                    TextEditor(text: $notes)
                        .frame(minHeight: 100)
                        .font(.body)
                        .overlay(alignment: .topLeading) {
                            if notes.isEmpty {
                                Text("Add personal notes for your reference...")
                                    .foregroundColor(Color(NSColor.placeholderTextColor))
                                    .font(.body)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("My Application Progress")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await handleSave() }
                    }
                    .disabled(isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Saving progress...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 400)
    }
    
    private func handleSave() async {
        isSaving = true
        errorMessage = nil
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await onSave(status, trimmedNotes.isEmpty ? nil : trimmedNotes)
            dismiss()
        } catch {
            errorMessage = "Failed to update progress: \(error.localizedDescription)"
            isSaving = false
        }
    }
}

// MARK: - View Group Interest & Progress Sheet (Member Breakdown)

struct ViewGroupInterestProgressSheet: View {
    let collegeName: String
    let members: [GroupMember]
    let profiles: [PeerProfile]
    let progressList: [GroupCollegeProgress]
    
    @Environment(\.dismiss) private var dismiss
    
    private func displayName(for userId: UUID) -> String {
        if let p = profiles.first(where: { $0.id == userId }) {
            return p.preferredName
        }
        return "Member"
    }
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Info header
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundColor(AppThemeManager.shared.selectedColor)
                    Text("Showing application status and interest levels for members of this group.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(NSColor.controlBackgroundColor))
                
                Divider()
                
                if members.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.2")
                            .font(.system(size: 36))
                            .foregroundColor(.secondary)
                        Text("No members in this group")
                            .font(.headline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    List {
                        ForEach(members) { member in
                            let prog = progressList.first(where: { $0.userId == member.userId })
                            HStack(alignment: .center, spacing: 12) {
                                // Member Name & Role
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(displayName(for: member.userId))
                                            .font(.headline)
                                            .foregroundColor(.primary)
                                        
                                        if member.role == "owner" {
                                            Text("Owner")
                                                .font(.caption2)
                                                .fontWeight(.semibold)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(AppThemeManager.shared.selectedColor.opacity(0.12))
                                                .foregroundColor(AppThemeManager.shared.selectedColor)
                                                .cornerRadius(3)
                                        }
                                    }
                                }
                                
                                Spacer()
                                
                                // Interest Level
                                HStack(spacing: 4) {
                                    if let level = prog?.interestLevel {
                                        FaceIconView(level: level, isSelected: true)
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundColor(level == 2 ? .green : (level == 1 ? .yellow : .red))
                                        
                                        Text(interestTitle(for: level))
                                            .font(.caption)
                                            .fontWeight(.medium)
                                            .foregroundColor(level == 2 ? .green : (level == 1 ? .yellow : .red))
                                    } else {
                                        Text("No interest set")
                                            .font(.caption)
                                            .italic()
                                            .foregroundColor(.secondary.opacity(0.7))
                                    }
                                }
                                .frame(minWidth: 120, alignment: .trailing)
                                
                                // Application Progress Badge
                                ProgressBadge(status: prog?.appStatus ?? "Not Started")
                                    .frame(minWidth: 100, alignment: .trailing)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("\(collegeName) — Group Members")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .controlSize(.regular)
                }
            }
        }
        .frame(minWidth: 500, minHeight: 400)
    }
    
    private func interestTitle(for level: Int) -> String {
        switch level {
        case 2: return "Interested"
        case 1: return "Maybe"
        case 0: return "Not interested"
        default: return ""
        }
    }
}

// MARK: - View Group Members Sheet

struct ViewGroupMembersSheet: View {
    let group: Group
    let initialMembers: [GroupMember]
    let initialProfiles: [PeerProfile]
    
    @State private var members: [GroupMember]
    @State private var profiles: [PeerProfile]
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedMemberForProfile: GroupMember?
    @State private var searchText = ""
    
    @Environment(\.dismiss) private var dismiss
    
    init(group: Group, members: [GroupMember], profiles: [PeerProfile]) {
        self.group = group
        self.initialMembers = members
        self.initialProfiles = profiles
        _members = State(initialValue: members)
        _profiles = State(initialValue: profiles)
    }
    
    private func profile(for userId: UUID) -> PeerProfile? {
        profiles.first(where: { $0.id == userId })
    }
    
    private func memberDisplayName(for member: GroupMember) -> String {
        if let p = profile(for: member.userId) {
            if let user = p.username, !user.trimmingCharacters(in: .whitespaces).isEmpty {
                return "@\(user)"
            }
            if let name = p.displayName, !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.contains("@") {
                return name
            }
        }
        return "Member"
    }
    
    private func roleBadgeText(for role: String) -> String {
        switch role.lowercased() {
        case "owner":
            return "Owner"
        case "admin":
            return "Admin"
        default:
            return "Member"
        }
    }
    
    private var filteredMembers: [GroupMember] {
        let trimmed = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed.isEmpty {
            return members
        }
        return members.filter { member in
            let name = memberDisplayName(for: member).lowercased()
            let role = member.role.lowercased()
            return name.contains(trimmed) || role.contains(trimmed)
        }
    }
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Info banner
                HStack(spacing: 8) {
                    Image(systemName: "person.2.fill")
                        .foregroundColor(AppThemeManager.shared.selectedColor)
                    Text("\(members.count) member\(members.count == 1 ? "" : "s") in \(group.name)")
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundColor(.primary)
                    Spacer()
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(NSColor.controlBackgroundColor))
                
                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                }
                
                Divider()
                
                if members.isEmpty && !isLoading {
                    VStack(spacing: 12) {
                        Image(systemName: "person.2")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text("No Members Found")
                            .font(.headline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(filteredMembers) { member in
                                VStack(spacing: 0) {
                                    HStack(spacing: 12) {
                                        Image(systemName: "person.crop.circle.fill")
                                            .font(.system(size: 32))
                                            .foregroundColor(AppThemeManager.shared.selectedColor)
                                        
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(memberDisplayName(for: member))
                                                    .font(.headline)
                                                    .foregroundColor(.primary)
                                                
                                                Text(roleBadgeText(for: member.role))
                                                    .font(.caption2)
                                                    .fontWeight(.semibold)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(
                                                        member.role.lowercased() == "owner"
                                                            ? Color.orange.opacity(0.18)
                                                            : AppThemeManager.shared.selectedColor.opacity(0.12)
                                                    )
                                                    .foregroundColor(
                                                        member.role.lowercased() == "owner"
                                                            ? .orange
                                                            : AppThemeManager.shared.selectedColor
                                                    )
                                                    .clipShape(Capsule())
                                            }
                                            
                                            if let displayName = profile(for: member.userId)?.displayName,
                                               !displayName.trimmingCharacters(in: .whitespaces).isEmpty,
                                               !displayName.contains("@"),
                                               profile(for: member.userId)?.username != nil,
                                               displayName != profile(for: member.userId)?.username {
                                                Text(displayName)
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                            }
                                        }
                                        
                                        Spacer()
                                        
                                        Button {
                                            selectedMemberForProfile = member
                                        } label: {
                                            Label("View Profile", systemImage: "person.crop.circle")
                                                .font(.subheadline)
                                                .fontWeight(.medium)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.regular)
                                        .help("View \(memberDisplayName(for: member))'s profile")
                                    }
                                    .padding(.vertical, 8)
                                    
                                    Divider()
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(group.name) — Group Members")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .task {
                if let gid = group.id, (members.isEmpty || profiles.isEmpty) {
                    isLoading = true
                    errorMessage = nil
                    do {
                        let fetchedMembers = try await GroupsService.fetchGroupMembers(groupId: gid)
                        let fetchedProfiles = try await GroupsService.fetchGroupMemberProfiles(groupId: gid)
                        await MainActor.run {
                            self.members = fetchedMembers
                            self.profiles = fetchedProfiles
                            self.isLoading = false
                        }
                    } catch {
                        await MainActor.run {
                            self.errorMessage = "Failed to load group members: \(error.localizedDescription)"
                            self.isLoading = false
                        }
                    }
                }
            }
            .sheet(item: $selectedMemberForProfile) { member in
                let p = profile(for: member.userId)
                FriendProfileView(
                    friendId: member.userId,
                    fallbackProfile: p.map { ConnectedProfile(from: $0) }
                )
            }
        }
        .frame(minWidth: 540, minHeight: 420)
    }
}

// MARK: - Add Group College Sheet

struct AddGroupCollegeSheet: View {
    let groupName: String
    let availablePrivateColleges: [PrivateCollege]
    var onAdd: (String, Date?, Date?) async throws -> Void
    
    @State private var collegeName = ""
    @State private var hasOpenDate = false
    @State private var appOpenDate = Date()
    @State private var hasDeadline = false
    @State private var appDeadline = Calendar.current.date(byAdding: .month, value: 2, to: Date()) ?? Date()
    @State private var selectedImportId: UUID? = nil
    
    @State private var isSaving = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.callout)
                    }
                }
                
                if !availablePrivateColleges.isEmpty {
                    Section("Quick Import from My Colleges") {
                        Picker("Select College", selection: $selectedImportId) {
                            Text("Enter custom college below...").tag(nil as UUID?)
                            ForEach(availablePrivateColleges) { col in
                                Text(col.name).tag(col.id as UUID?)
                            }
                        }
                        .onChange(of: selectedImportId) { _, newId in
                            let defaultDeadline = Calendar.current.date(byAdding: .month, value: 2, to: Date()) ?? Date()
                            guard let newId, let col = availablePrivateColleges.first(where: { $0.id == newId }) else {
                                collegeName = ""
                                hasOpenDate = false
                                appOpenDate = Date()
                                hasDeadline = false
                                appDeadline = defaultDeadline
                                return
                            }
                            
                            collegeName = col.name
                            if let open = col.appOpenDate {
                                hasOpenDate = true
                                appOpenDate = open
                            } else {
                                hasOpenDate = false
                                appOpenDate = Date()
                            }
                            if let deadline = col.appDeadline {
                                hasDeadline = true
                                appDeadline = deadline
                            } else {
                                hasDeadline = false
                                appDeadline = defaultDeadline
                            }
                        }
                    }
                }
                
                Section("Group College Details") {
                    TextField("College Name", text: $collegeName, prompt: Text("e.g. Georgia Tech, MIT, Stanford"))
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                }
                
                Section("Application Dates") {
                    Toggle("Set Opening Date", isOn: $hasOpenDate)
                    if hasOpenDate {
                        DatePicker("Opens", selection: $appOpenDate, displayedComponents: [.date])
                    }
                    
                    Toggle("Set Deadline", isOn: $hasDeadline)
                    if hasDeadline {
                        DatePicker("Deadline", selection: $appDeadline, displayedComponents: [.date])
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add College to \(groupName)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add to Group") {
                        Task { await handleSave() }
                    }
                    .disabled(collegeName.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Adding college to group...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 500, minHeight: 400)
    }
    
    private func handleSave() async {
        let trimmedName = collegeName.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else {
            errorMessage = "College name is required."
            return
        }
        
        isSaving = true
        errorMessage = nil
        
        do {
            try await onAdd(
                trimmedName,
                hasOpenDate ? appOpenDate : nil,
                hasDeadline ? appDeadline : nil
            )
            dismiss()
        } catch {
            errorMessage = "Failed to add college: \(error.localizedDescription)"
            isSaving = false
        }
    }
}

// MARK: - Shared Colleges View (Single Shared Pool)

struct SharedCollegesView: View {
    let connection: Connection
    var onBack: (() -> Void)? = nil
    
    @State private var sharedColleges: [SharedCollege] = []
    @State private var progressList: [SharedCollegeProgress] = []
    @State private var progressByCollegeAndUser: [UUID: [UUID: SharedCollegeProgress]] = [:]
    @State private var friendProfile: PeerProfile?
    @State private var myColleges: [PrivateCollege] = []
    @State private var resolvedUserId: UUID?
    
    @State private var showingAddCollegeSheet = false
    @State private var showingFriendProfileSheet = false
    @State private var editingCollegeForProgress: SharedCollege?
    @State private var collegeToDelete: SharedCollege?
    @State private var showingDeleteConfirm = false
    
    @State private var isLoading = false
    @State private var errorMessage: String?
    
    // Concurrency / optimistic version tracking for 1-on-1 interest
    @State private var interestVersions: [UUID: Int] = [:]
    
    var myId: UUID? {
        AuthViewModel.shared.currentProfile?.id
            ?? resolvedUserId
            ?? SupabaseManager.client.auth.currentUser?.id
    }
    
    var friendId: UUID? {
        guard let myId = myId else { return nil }
        return connection.user1Id == myId ? connection.user2Id : connection.user1Id
    }
    
    var friendDisplayName: String {
        if let username = friendProfile?.username, !username.trimmingCharacters(in: .whitespaces).isEmpty {
            return username
        }
        if let name = friendProfile?.displayName, !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.contains("@") {
            return name
        }
        return "Friend"
    }
    
    var body: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: "Shared Colleges with \(friendDisplayName)", backTitle: "Shared Colleges", backButtonSize: .large, onBack: onBack) {
                HStack(spacing: 8) {
                    DetailHeaderCircleButton(
                        title: "Refresh",
                        systemImage: "arrow.clockwise",
                        isDisabled: isLoading,
                        controlSize: .large
                    ) {
                        Task { await fetchSharedCollegesData() }
                    }
                    
                    DetailHeaderCircleButton(
                        title: "Add College",
                        systemImage: "plus",
                        isProminent: true,
                        controlSize: .large
                    ) {
                        showingAddCollegeSheet = true
                    }
                }
            }
            
            // Friend / Connection Header with "View Profile"
            HStack(spacing: 12) {
                Image(systemName: "person.2.circle.fill")
                    .font(.title2)
                    .foregroundColor(AppThemeManager.shared.selectedColor)
                
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(friendDisplayName)
                            .font(.headline)
                            .foregroundColor(.primary)
                        
                        Text("Connected Friend")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppThemeManager.shared.selectedColor.opacity(0.12))
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                            .clipShape(Capsule())
                    }
                    
                    if let username = friendProfile?.username, !username.isEmpty {
                        Text("@\(username)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                
                Spacer()
                
                Button {
                    showingFriendProfileSheet = true
                } label: {
                    Label("View Profile", systemImage: "person.crop.circle")
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("View \(friendDisplayName)'s profile and shared colleges")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.8))
            .overlay(
                Rectangle()
                    .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
            )
            
            if let errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Dismiss") {
                        self.errorMessage = nil
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.blue)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
            }
            
            if sharedColleges.isEmpty && !isLoading {
                VStack(spacing: 16) {
                    Image(systemName: "building.columns")
                        .font(.system(size: 50))
                        .foregroundColor(.secondary)
                    Text("No Shared Colleges Yet")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("Colleges added here belong to your shared connection with \(friendDisplayName). Both of you see the exact same colleges and dates, while managing your own personal interest level and application progress.")
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 480)
                    
                    Button {
                        showingAddCollegeSheet = true
                    } label: {
                        Label("Add College to Shared Pool", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List {
                    let todayStart = Calendar.current.startOfDay(for: Date())
                    ForEach(sharedColleges) { college in
                        SharedCollegeCardView(
                            college: college,
                            friendDisplayName: friendDisplayName,
                            myProgress: getProgress(for: college, userId: myId),
                            friendProgress: getProgress(for: college, userId: friendId),
                            todayStart: todayStart,
                            onSelectMyInterest: { col, level in
                                setMyInterestOptimistic(for: col, interestLevel: level)
                            },
                            onEditMyProgress: { col in
                                editingCollegeForProgress = col
                            },
                            onDelete: { col in
                                collegeToDelete = col
                                showingDeleteConfirm = true
                            }
                        )
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .task {
            _ = try? await resolveCurrentUserId()
            async let sharedDataTask: Void = fetchSharedCollegesData()
            async let friendProfileTask: Void = fetchFriendProfile()
            async let privateCollegesTask: Void = fetchMyPrivateColleges()
            _ = await (sharedDataTask, friendProfileTask, privateCollegesTask)
        }
        .sheet(isPresented: $showingAddCollegeSheet) {
            AddSharedCollegeSheet(
                availablePrivateColleges: myColleges,
                onAdd: { name, openDate, deadline, initialStatus, initialNotes in
                    try await addSharedCollege(name: name, openDate: openDate, deadline: deadline, initialStatus: initialStatus, initialNotes: initialNotes)
                }
            )
        }
        .sheet(item: $editingCollegeForProgress) { col in
            let prog = getProgress(for: col, userId: myId)
            EditMyProgressSheet(
                college: col,
                initialStatus: prog.status,
                initialNotes: prog.notes ?? ""
            ) { newStatus, newNotes in
                try await saveMyProgress(for: col, status: newStatus, notes: newNotes)
            }
        }
        .sheet(isPresented: $showingFriendProfileSheet) {
            if let fId = friendId {
                FriendProfileView(
                    friendId: fId,
                    fallbackProfile: friendProfile.map { ConnectedProfile(from: $0) }
                )
            }
        }
        .confirmationDialog(
            "Remove \(collegeToDelete?.displayName ?? "College") from Shared Pool?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Remove from Shared Pool", role: .destructive) {
                if let toDelete = collegeToDelete {
                    Task { await deleteSharedCollege(toDelete) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove this college from the shared connection list for both you and \(friendDisplayName).")
        }
    }
    
    // MARK: - Data Helpers
    
    private func rebuildProgressIndex() {
        var map: [UUID: [UUID: SharedCollegeProgress]] = [:]
        for entry in progressList {
            var userMap = map[entry.sharedCollegeId] ?? [:]
            userMap[entry.userId] = entry
            map[entry.sharedCollegeId] = userMap
        }
        progressByCollegeAndUser = map
    }
    
    private func getProgress(for college: SharedCollege, userId: UUID?) -> SharedCollegeProgress {
        guard let cid = college.id, let uid = userId else {
            return SharedCollegeProgress(sharedCollegeId: college.id ?? UUID(), userId: userId ?? UUID(), appStatus: "Not Started", interestLevel: nil)
        }
        return progressByCollegeAndUser[cid]?[uid] ?? SharedCollegeProgress(sharedCollegeId: cid, userId: uid, appStatus: "Not Started", interestLevel: nil)
    }
    
    // MARK: - API Calls
    
    private func resolveCurrentUserId() async throws -> UUID {
        if let existing = myId {
            return existing
        }
        let uid = try await GroupsService.currentUserId()
        await MainActor.run {
            self.resolvedUserId = uid
        }
        return uid
    }
    
    private func fetchFriendProfile() async {
        guard let fId = friendId else { return }
        do {
            let profiles: [PeerProfile] = try await SupabaseManager.client
                .rpc("get_peer_profiles", params: ["target_ids": [fId]])
                .execute()
                .value
            
            await MainActor.run {
                self.friendProfile = profiles.first
            }
        } catch {
            print("Error fetching friend profile: \(error)")
            await MainActor.run {
                if self.errorMessage == nil {
                    self.errorMessage = "Could not load friend profile: \(error.localizedDescription)"
                }
            }
        }
    }
    
    private func fetchMyPrivateColleges() async {
        do {
            let uid = try await resolveCurrentUserId()
            let priv: [PrivateCollege] = try await SupabaseManager.client
                .from("private_colleges")
                .select()
                .eq("user_id", value: uid)
                .order("name", ascending: true)
                .execute()
                .value
            await MainActor.run {
                self.myColleges = priv
            }
        } catch {
            print("Error fetching private colleges: \(error)")
        }
    }
    
    private func fetchSharedCollegesData() async {
        guard let cid = connection.id else {
            await MainActor.run {
                self.errorMessage = "Connection ID is missing."
            }
            return
        }
        isLoading = true
        errorMessage = nil
        
        do {
            // 1. Fetch colleges belonging to this connection
            let fetchedColleges: [SharedCollege] = try await SupabaseManager.client
                .from("shared_colleges")
                .select()
                .eq("connection_id", value: cid)
                .order("created_at", ascending: false)
                .execute()
                .value
            
            let scIds = fetchedColleges.compactMap(\.id)
            
            // 2. Fetch progress entries scoped to this connection's shared colleges
            let fetchedProgress: [SharedCollegeProgress]
            if scIds.isEmpty {
                fetchedProgress = []
            } else {
                fetchedProgress = try await SupabaseManager.client
                    .from("shared_college_progress")
                    .select()
                    .in("shared_college_id", values: scIds)
                    .execute()
                    .value
            }
            
            var indexedProgress: [UUID: [UUID: SharedCollegeProgress]] = [:]
            for entry in fetchedProgress {
                var userMap = indexedProgress[entry.sharedCollegeId] ?? [:]
                userMap[entry.userId] = entry
                indexedProgress[entry.sharedCollegeId] = userMap
            }
            
            await MainActor.run {
                self.sharedColleges = fetchedColleges
                self.progressList = fetchedProgress
                self.progressByCollegeAndUser = indexedProgress
                self.isLoading = false
            }
        } catch {
            print("Error fetching shared pool data: \(error)")
            await MainActor.run {
                self.errorMessage = "Failed to load shared colleges: \(error.localizedDescription)"
                self.isLoading = false
            }
        }
    }
    
    private func addSharedCollege(name: String, openDate: Date?, deadline: Date?, initialStatus: String, initialNotes: String?) async throws {
        guard let cid = connection.id else {
            throw GroupsServiceError.missingId
        }
        let uid = try await resolveCurrentUserId()
        
        let formattedName = SharedCollege.formatName(title: name, openDate: openDate, deadline: deadline)
        let newSC = SharedCollege(connectionId: cid, name: formattedName, addedBy: uid)
        
        let inserted: SharedCollege = try await SupabaseManager.client
            .from("shared_colleges")
            .insert(newSC)
            .select()
            .single()
            .execute()
            .value
        
        // Save initial progress with compensating rollback if progress insert fails
        if let scId = inserted.id {
            let payload = SharedCollegeProgress.formatPayload(status: initialStatus, notes: initialNotes)
            let initialProg = SharedCollegeProgress(sharedCollegeId: scId, userId: uid, appStatus: payload, interestLevel: nil)
            
            do {
                _ = try await SupabaseManager.client
                    .from("shared_college_progress")
                    .upsert(initialProg, onConflict: "shared_college_id,user_id")
                    .execute()
                
                await MainActor.run {
                    self.progressList.removeAll(where: { $0.sharedCollegeId == scId && $0.userId == uid })
                    self.progressList.append(initialProg)
                    self.rebuildProgressIndex()
                }
            } catch let progressError {
                // Attempt compensating delete of the newly created shared_colleges row
                do {
                    try await SupabaseManager.client
                        .from("shared_colleges")
                        .delete()
                        .eq("id", value: scId)
                        .execute()
                } catch {
                    // Compensating delete failed: keep the created college visible so user does not hit duplicates
                    await MainActor.run {
                        if !self.sharedColleges.contains(where: { $0.id == scId }) {
                            withAnimation(AppMotion.quick) {
                                self.sharedColleges.insert(inserted, at: 0)
                            }
                        }
                        self.errorMessage = "College was added, but initial progress failed to save. Update progress on the card."
                    }
                    throw NSError(
                        domain: "SharedColleges",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "College was created, but initial progress could not be saved (\(progressError.localizedDescription)). Please update progress on the card."]
                    )
                }
                throw progressError
            }
        }
        
        await MainActor.run {
            withAnimation(AppMotion.quick) {
                self.sharedColleges.insert(inserted, at: 0)
            }
        }
    }
    
    private func saveMyProgress(for college: SharedCollege, status: String, notes: String?) async throws {
        guard let cid = college.id else {
            throw GroupsServiceError.missingId
        }
        let uid = try await resolveCurrentUserId()
        
        let payload = SharedCollegeProgress.formatPayload(status: status, notes: notes)
        let statusUpdate = SharedStatusUpdatePayload(appStatus: payload)
        
        let updatedRows: [SharedCollegeProgress] = try await SupabaseManager.client
            .from("shared_college_progress")
            .update(statusUpdate)
            .eq("shared_college_id", value: cid)
            .eq("user_id", value: uid)
            .select()
            .execute()
            .value
        
        let saved: SharedCollegeProgress
        if let updated = updatedRows.first {
            saved = updated
        } else {
            let existingInterest = progressByCollegeAndUser[cid]?[uid]?.interestLevel
            let newRow = SharedCollegeProgress(sharedCollegeId: cid, userId: uid, appStatus: payload, interestLevel: existingInterest)
            do {
                saved = try await SupabaseManager.client
                    .from("shared_college_progress")
                    .insert(newRow)
                    .select()
                    .single()
                    .execute()
                    .value
            } catch {
                let retryRows: [SharedCollegeProgress] = try await SupabaseManager.client
                    .from("shared_college_progress")
                    .update(statusUpdate)
                    .eq("shared_college_id", value: cid)
                    .eq("user_id", value: uid)
                    .select()
                    .execute()
                    .value
                if let retried = retryRows.first {
                    saved = retried
                } else {
                    throw error
                }
            }
        }
        
        await MainActor.run {
            if let idx = self.progressList.firstIndex(where: { $0.sharedCollegeId == cid && $0.userId == uid }) {
                self.progressList[idx].appStatus = saved.appStatus
            } else {
                self.progressList.append(saved)
            }
            self.rebuildProgressIndex()
        }
    }
    
    private func setMyInterestOptimistic(for college: SharedCollege, interestLevel: Int) {
        guard let cid = college.id, let uid = myId else {
            self.errorMessage = "Unable to update your interest right now."
            return
        }
        
        let nextVersion = (interestVersions[cid] ?? 0) + 1
        interestVersions[cid] = nextVersion
        
        let previousProg = progressByCollegeAndUser[cid]?[uid]
        let previousInterestLevel = previousProg?.interestLevel
        let hadRow = (previousProg != nil)
        
        // Toggle behavior: tapping the already selected interest deselects it (sets to nil)
        let newInterestLevel: Int? = (previousInterestLevel == interestLevel) ? nil : interestLevel
        
        // 1. Immediate optimistic UI update touching ONLY interestLevel
        if let idx = self.progressList.firstIndex(where: { $0.sharedCollegeId == cid && $0.userId == uid }) {
            self.progressList[idx].interestLevel = newInterestLevel
        } else {
            self.progressList.append(SharedCollegeProgress(sharedCollegeId: cid, userId: uid, appStatus: nil, interestLevel: newInterestLevel))
        }
        self.rebuildProgressIndex()
        
        // 2. Asynchronous background sync updating ONLY interest_level
        Task {
            let interestUpdate = SharedInterestUpdatePayload(interestLevel: newInterestLevel)
            do {
                let updatedRows: [SharedCollegeProgress] = try await SupabaseManager.client
                    .from("shared_college_progress")
                    .update(interestUpdate)
                    .eq("shared_college_id", value: cid)
                    .eq("user_id", value: uid)
                    .select()
                    .execute()
                    .value
                
                let saved: SharedCollegeProgress
                if let updated = updatedRows.first {
                    saved = updated
                } else {
                    let newRow = SharedCollegeProgress(sharedCollegeId: cid, userId: uid, appStatus: nil, interestLevel: newInterestLevel)
                    do {
                        saved = try await SupabaseManager.client
                            .from("shared_college_progress")
                            .insert(newRow)
                            .select()
                            .single()
                            .execute()
                            .value
                    } catch {
                        let retryRows: [SharedCollegeProgress] = try await SupabaseManager.client
                            .from("shared_college_progress")
                            .update(interestUpdate)
                            .eq("shared_college_id", value: cid)
                            .eq("user_id", value: uid)
                            .select()
                            .execute()
                            .value
                        if let retried = retryRows.first {
                            saved = retried
                        } else {
                            throw error
                        }
                    }
                }
                
                await MainActor.run {
                    if self.interestVersions[cid] == nextVersion {
                        if let idx = self.progressList.firstIndex(where: { $0.sharedCollegeId == cid && $0.userId == uid }) {
                            self.progressList[idx].interestLevel = saved.interestLevel
                        } else {
                            self.progressList.append(saved)
                        }
                        self.rebuildProgressIndex()
                    }
                }
            } catch {
                print("Error updating interest level: \(error)")
                await MainActor.run {
                    if self.interestVersions[cid] == nextVersion {
                        if let idx = self.progressList.firstIndex(where: { $0.sharedCollegeId == cid && $0.userId == uid }) {
                            if !hadRow && self.progressList[idx].appStatus == nil {
                                self.progressList.remove(at: idx)
                            } else {
                                self.progressList[idx].interestLevel = previousInterestLevel
                            }
                        }
                        self.rebuildProgressIndex()
                        self.errorMessage = "Couldn't update your interest: \(error.localizedDescription)"
                    }
                }
            }
        }
    }
    
    private func deleteSharedCollege(_ college: SharedCollege) async {
        guard let cid = college.id else {
            await MainActor.run {
                self.errorMessage = "Failed to remove college: missing ID."
            }
            return
        }
        
        let previousIndex = sharedColleges.firstIndex(where: { $0.id == cid })
        let removedProgress = Array((progressByCollegeAndUser[cid] ?? [:]).values)
        
        // Optimistic UI removal for instant feedback
        await MainActor.run {
            self.errorMessage = nil
            withAnimation(AppMotion.quick) {
                self.sharedColleges.removeAll(where: { $0.id == cid })
                self.progressList.removeAll(where: { $0.sharedCollegeId == cid })
                self.rebuildProgressIndex()
            }
        }
        
        do {
            let deletedRows: [SharedCollege] = try await SupabaseManager.client
                .from("shared_colleges")
                .delete()
                .eq("id", value: cid)
                .select()
                .execute()
                .value
            
            guard !deletedRows.isEmpty else {
                throw GroupsServiceError.deleteNotAllowed
            }
        } catch {
            print("Error deleting shared college: \(error)")
            // Rollback local state if the delete was rejected or affected 0 rows
            await MainActor.run {
                withAnimation(AppMotion.quick) {
                    if !self.sharedColleges.contains(where: { $0.id == cid }) {
                        let restoreIndex = min(previousIndex ?? 0, self.sharedColleges.count)
                        self.sharedColleges.insert(college, at: restoreIndex)
                    }
                    for prog in removedProgress where !self.progressList.contains(where: { $0.sharedCollegeId == prog.sharedCollegeId && $0.userId == prog.userId }) {
                        self.progressList.append(prog)
                    }
                    self.rebuildProgressIndex()
                }
                self.errorMessage = "Failed to remove college: \(error.localizedDescription)"
            }
        }
    }
}

private nonisolated struct SharedStatusUpdatePayload: Encodable, Sendable {
    let appStatus: String
    
    enum CodingKeys: String, CodingKey {
        case appStatus = "app_status"
    }
}

private nonisolated struct SharedInterestUpdatePayload: Encodable, Sendable {
    let interestLevel: Int?
    
    enum CodingKeys: String, CodingKey {
        case interestLevel = "interest_level"
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let interestLevel {
            try container.encode(interestLevel, forKey: .interestLevel)
        } else {
            try container.encodeNil(forKey: .interestLevel)
        }
    }
}

// MARK: - Interest Selector View (0 = Not interested, 1 = Maybe, 2 = Interested)

struct PersonalInterestSelectorView: View {
    let interestLevel: Int?
    let isInteractive: Bool
    var onSelect: ((Int) -> Void)? = nil
    
    var body: some View {
        HStack(spacing: 6) {
            interestOptionButton(
                level: 0,
                iconName: "face.dashed",
                fallbackIconName: "hand.thumbsdown.fill",
                title: "Not interested",
                activeColor: .red
            )
            
            interestOptionButton(
                level: 1,
                iconName: "minus.circle.fill",
                fallbackIconName: "questionmark.circle.fill",
                title: "Maybe",
                activeColor: .yellow
            )
            
            interestOptionButton(
                level: 2,
                iconName: "face.smiling.inverse",
                fallbackIconName: "hand.thumbsup.fill",
                title: "Interested",
                activeColor: .green
            )
        }
        .frame(maxWidth: 340, alignment: .leading)
    }
    
    @ViewBuilder
    private func interestOptionButton(
        level: Int,
        iconName: String,
        fallbackIconName: String,
        title: String,
        activeColor: Color
    ) -> some View {
        let isSelected = (interestLevel == level)
        
        Button {
            if isInteractive {
                onSelect?(level)
            }
        } label: {
            HStack(spacing: 5) {
                FaceIconView(level: level, isSelected: isSelected)
                    .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? activeColor.opacity(0.18) : Color.secondary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? activeColor.opacity(0.75) : Color.secondary.opacity(0.22), lineWidth: isSelected ? 1.5 : 1)
            )
            .foregroundColor(isSelected ? activeColor : (isInteractive ? .secondary : .secondary.opacity(0.6)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .disabled(!isInteractive)
        .help(isInteractive ? (isSelected ? "Selected: \(title) (click to deselect)" : "Set interest to \(title)") : "\(title)")
    }
}

// MARK: - Native Face Icon View

struct FaceIconView: View {
    let level: Int
    let isSelected: Bool
    
    var body: some View {
        switch level {
        case 0:
            // Red frowning face / Not interested
            Image(systemName: "face.dashed")
        case 1:
            // Yellow neutral face / Maybe
            Image(systemName: "minus.circle.fill")
        case 2:
            // Green smiling face / Interested
            Image(systemName: "face.smiling.inverse")
        default:
            Image(systemName: "circle")
        }
    }
}

// MARK: - Shared College Card View (Wide Horizontal Card)

struct SharedCollegeCardView: View {
    let college: SharedCollege
    let friendDisplayName: String
    let myProgress: SharedCollegeProgress
    let friendProgress: SharedCollegeProgress
    var todayStart: Date = Calendar.current.startOfDay(for: Date())
    
    var onSelectMyInterest: (SharedCollege, Int) -> Void
    var onEditMyProgress: (SharedCollege) -> Void
    var onDelete: (SharedCollege) -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // TOP ROW: College Name & Shared Dates & Delete button
            HStack(alignment: .center, spacing: 18) {
                // College Name
                Text(college.displayName)
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                    .frame(minWidth: 200, maxWidth: 320, alignment: .leading)
                    .lineLimit(2)
                
                Divider()
                    .frame(height: 20)
                    .opacity(0.4)
                
                // Shared Dates Section
                HStack(spacing: 20) {
                    // Application Opening Date
                    HStack(spacing: 6) {
                        Image(systemName: "calendar.badge.clock")
                            .foregroundColor(.blue)
                            .font(.subheadline)
                            .frame(width: 16)
                        if let openDate = college.appOpenDate {
                            Text("Opens: \(openDate, format: .dateTime.month(.abbreviated).day().year())")
                                .font(.subheadline)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                            Text("• \(openDateSupplementary(openDate))")
                                .font(.caption)
                                .foregroundColor(openDateColor(openDate))
                        } else {
                            Text("Opens: Not specified")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    // Application Deadline
                    HStack(spacing: 6) {
                        Image(systemName: "calendar")
                            .foregroundColor(college.appDeadline.map { isOverdue($0) ? .red : .primary } ?? .secondary.opacity(0.5))
                            .font(.subheadline)
                            .frame(width: 16)
                        if let deadline = college.appDeadline {
                            Text("Deadline: \(deadline, format: .dateTime.month(.abbreviated).day().year())")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundColor(isOverdue(deadline) ? .red : .primary)
                            Text("• \(deadlineSupplementary(deadline))")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(deadlineColor(deadline))
                        } else {
                            Text("Deadline: Not specified")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                
                Spacer()
                
                // Remove Button
                Button {
                    onDelete(college)
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Remove from shared pool")
            }
            
            Divider()
                .opacity(0.3)
            
            // BOTTOM ROW: Personal Progress & Personal Interest (You & Friend)
            HStack(alignment: .top, spacing: 20) {
                // YOU Section (Status, Notes, Interactive Interest Selector)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("You:")
                            .font(.subheadline)
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                        
                        ProgressBadge(status: myProgress.status)
                        
                        Button {
                            onEditMyProgress(college)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "pencil")
                                    .font(.system(size: 10))
                                Text("Edit")
                                    .font(.caption2)
                                    .fontWeight(.medium)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .frame(minHeight: 24)
                            .background(Color.secondary.opacity(0.12))
                            .cornerRadius(5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                        .help("Update your status and notes")
                    }
                    
                    if let notes = myProgress.notes, !notes.isEmpty {
                        Text("Notes: \(notes)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    } else {
                        Text("No notes added")
                            .font(.caption)
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                    
                    // You: Personal Interest Selector (Interactive)
                    HStack(spacing: 6) {
                        Text("Interest:")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        
                        PersonalInterestSelectorView(
                            interestLevel: myProgress.interestLevel,
                            isInteractive: true,
                            onSelect: { level in
                                onSelectMyInterest(college, level)
                            }
                        )
                    }
                    .padding(.top, 2)
                }
                .frame(minWidth: 330, maxWidth: 440, alignment: .leading)
                
                Divider()
                    .frame(height: 58)
                    .opacity(0.3)
                
                // FRIEND Section (Status, Notes, Read-only Interest Display)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("\(friendDisplayName):")
                            .font(.subheadline)
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                        
                        ProgressBadge(status: friendProgress.status)
                    }
                    
                    if let notes = friendProgress.notes, !notes.isEmpty {
                        Text("Notes: \(notes)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    } else {
                        Text("No notes added")
                            .font(.caption)
                            .foregroundColor(.secondary.opacity(0.6))
                    }
                    
                    // Friend: Personal Interest Display (Read-Only)
                    HStack(spacing: 6) {
                        Text("Interest:")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        
                        if let friendInterest = friendProgress.interestLevel {
                            PersonalInterestSelectorView(
                                interestLevel: friendInterest,
                                isInteractive: false,
                                onSelect: nil
                            )
                        } else {
                            Text("No interest selected yet")
                                .font(.caption)
                                .italic()
                                .foregroundColor(.secondary.opacity(0.7))
                                .padding(.vertical, 2)
                        }
                    }
                    .padding(.top, 2)
                }
                .frame(minWidth: 290, maxWidth: 440, alignment: .leading)
                
                Spacer()
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.55))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.36), lineWidth: 1.25)
        )
    }
    
    // Helpers for dates
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < todayStart
    }
    
    private func deadlineSupplementary(_ deadline: Date) -> String {
        let calendar = Calendar.current
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let components = calendar.dateComponents([.day], from: todayStart, to: startOfDeadline)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "Overdue by \(abs(days)) day\(abs(days) == 1 ? "" : "s")"
        } else if days == 0 {
            return "Due today"
        } else if days == 1 {
            return "Due tomorrow"
        } else {
            return "\(days) days remaining"
        }
    }
    
    private func deadlineColor(_ deadline: Date) -> Color {
        let calendar = Calendar.current
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let days = calendar.dateComponents([.day], from: todayStart, to: startOfDeadline).day ?? 0
        if days < 0 {
            return .red
        } else if days <= 3 {
            return .orange
        } else {
            return .secondary
        }
    }
    
    private func openDateSupplementary(_ openDate: Date) -> String {
        let calendar = Calendar.current
        let startOfOpen = calendar.startOfDay(for: openDate)
        let components = calendar.dateComponents([.day], from: todayStart, to: startOfOpen)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "Opened \(abs(days)) day\(abs(days) == 1 ? "" : "s") ago"
        } else if days == 0 {
            return "Opens today"
        } else if days == 1 {
            return "Opens tomorrow"
        } else {
            return "Opens in \(days) days"
        }
    }
    
    private func openDateColor(_ openDate: Date) -> Color {
        let calendar = Calendar.current
        let startOfOpen = calendar.startOfDay(for: openDate)
        let days = calendar.dateComponents([.day], from: todayStart, to: startOfOpen).day ?? 0
        if days <= 0 {
            return .green
        } else {
            return .secondary
        }
    }
}

// MARK: - Add Shared College Sheet

struct AddSharedCollegeSheet: View {
    let availablePrivateColleges: [PrivateCollege]
    var onAdd: (String, Date?, Date?, String, String?) async throws -> Void
    
    @State private var collegeName = ""
    @State private var hasOpenDate = false
    @State private var appOpenDate = Date()
    @State private var hasDeadline = false
    @State private var appDeadline = Calendar.current.date(byAdding: .month, value: 2, to: Date()) ?? Date()
    @State private var myInitialStatus = "Not Started"
    @State private var myInitialNotes = ""
    @State private var selectedImportId: UUID? = nil
    
    @State private var isSaving = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.callout)
                    }
                }
                
                if !availablePrivateColleges.isEmpty {
                    Section("Quick Import from My Colleges") {
                        Picker("Select College", selection: $selectedImportId) {
                            Text("Enter custom college below...").tag(nil as UUID?)
                            ForEach(availablePrivateColleges) { col in
                                Text(col.name).tag(col.id as UUID?)
                            }
                        }
                        .onChange(of: selectedImportId) { _, newId in
                            let defaultDeadline = Calendar.current.date(byAdding: .month, value: 2, to: Date()) ?? Date()
                            guard let newId, let col = availablePrivateColleges.first(where: { $0.id == newId }) else {
                                collegeName = ""
                                hasOpenDate = false
                                appOpenDate = Date()
                                hasDeadline = false
                                appDeadline = defaultDeadline
                                myInitialStatus = "Not Started"
                                myInitialNotes = ""
                                return
                            }
                            
                            collegeName = col.name
                            if let open = col.appOpenDate {
                                hasOpenDate = true
                                appOpenDate = open
                            } else {
                                hasOpenDate = false
                                appOpenDate = Date()
                            }
                            if let deadline = col.appDeadline {
                                hasDeadline = true
                                appDeadline = deadline
                            } else {
                                hasDeadline = false
                                appDeadline = defaultDeadline
                            }
                            myInitialStatus = col.progressStatus ?? "Not Started"
                            myInitialNotes = col.notes ?? ""
                        }
                    }
                }
                
                Section("Shared College Details") {
                    TextField("College Name", text: $collegeName, prompt: Text("e.g. Georgia Tech, MIT, Stanford"))
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                }
                
                Section("Shared Application Dates") {
                    Toggle("Set Opening Date", isOn: $hasOpenDate)
                    if hasOpenDate {
                        DatePicker("Opens", selection: $appOpenDate, displayedComponents: [.date])
                    }
                    
                    Toggle("Set Deadline", isOn: $hasDeadline)
                    if hasDeadline {
                        DatePicker("Deadline", selection: $appDeadline, displayedComponents: [.date])
                    }
                }
                
                Section("Your Personal Application Status") {
                    Picker("My Status", selection: $myInitialStatus) {
                        ForEach(CollegeProgressStatus.allCases) { s in
                            Text(s.rawValue).tag(s.rawValue)
                        }
                    }
                    
                    TextField("My Notes (personal)", text: $myInitialNotes, axis: .vertical)
                        .lineLimit(2...4)
                    
                    Text("Notes entered here will be visible to your connected friend.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add to Shared Pool")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add to Pool") {
                        Task { await handleSave() }
                    }
                    .disabled(collegeName.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Adding college to shared pool...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 500, minHeight: 480)
    }
    
    private func handleSave() async {
        let trimmedName = collegeName.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else {
            errorMessage = "College name is required."
            return
        }
        
        isSaving = true
        errorMessage = nil
        
        let trimmedNotes = myInitialNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        
        do {
            try await onAdd(
                trimmedName,
                hasOpenDate ? appOpenDate : nil,
                hasDeadline ? appDeadline : nil,
                myInitialStatus,
                trimmedNotes.isEmpty ? nil : trimmedNotes
            )
            dismiss()
        } catch {
            errorMessage = "Failed to add college: \(error.localizedDescription)"
            isSaving = false
        }
    }
}

// MARK: - Edit My Progress Sheet

struct EditMyProgressSheet: View {
    let college: SharedCollege
    let initialStatus: String
    let initialNotes: String
    var onSave: (String, String?) async throws -> Void
    
    @State private var status: String
    @State private var notes: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss
    
    init(college: SharedCollege, initialStatus: String, initialNotes: String, onSave: @escaping (String, String?) async throws -> Void) {
        self.college = college
        self.initialStatus = initialStatus
        self.initialNotes = initialNotes
        self.onSave = onSave
        _status = State(initialValue: initialStatus)
        _notes = State(initialValue: initialNotes)
    }
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.callout)
                    }
                }
                
                Section {
                    Text("Updating your personal progress for **\(college.displayName)**. Your partner will see this status and notes, but it does not change their progress.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                
                Section("Your Application Progress") {
                    Picker("Status", selection: $status) {
                        ForEach(CollegeProgressStatus.allCases) { s in
                            Text(s.rawValue).tag(s.rawValue)
                        }
                    }
                }
                
                Section("Your Personal Notes") {
                    TextEditor(text: $notes)
                        .frame(minHeight: 100)
                        .font(.body)
                        .overlay(alignment: .topLeading) {
                            if notes.isEmpty {
                                Text("Add personal notes (e.g. 'Finished personal statement', 'Interview on Friday')...")
                                    .foregroundColor(Color(NSColor.placeholderTextColor))
                                    .font(.body)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("My Application Progress")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await handleSave() }
                    }
                    .disabled(isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Saving progress...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 400)
    }
    
    private func handleSave() async {
        isSaving = true
        errorMessage = nil
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        
        do {
            try await onSave(status, trimmedNotes.isEmpty ? nil : trimmedNotes)
            dismiss()
        } catch {
            errorMessage = "Failed to save: \(error.localizedDescription)"
            isSaving = false
        }
    }
}

// MARK: - Friend Profile View (Connected Peer Profile & Read-Only Shared Colleges)

struct FriendProfileView: View {
    let friendId: UUID
    var fallbackProfile: ConnectedProfile? = nil
    
    @State private var profile: ConnectedProfile?
    @State private var sharedColleges: [SharedFriendCollege] = []
    @State private var isLoadingProfile = true
    @State private var isLoadingColleges = false
    @State private var isNotConnected = false
    @State private var isSharingDisabled = false
    @State private var profileError: String?
    @State private var collegesError: String?
    
    @Environment(\.dismiss) private var dismiss
    
    private var currentUserId: UUID? {
        AuthViewModel.shared.currentProfile?.id ?? SupabaseManager.client.auth.currentUser?.id
    }
    
    var displayName: String {
        if let username = profile?.username, !username.trimmingCharacters(in: .whitespaces).isEmpty {
            return "@\(username)"
        }
        if let name = profile?.displayName, !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.contains("@") {
            return name
        }
        return "ourUnis Member"
    }
    
    private var relationshipBadgeText: String {
        if friendId == currentUserId {
            return "You"
        }
        if profile?.isConnected == true {
            return "Connected Friend"
        }
        return "Group Member"
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Header Card: Friend Identity Banner
                    HStack(spacing: 16) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 52))
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                        
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(displayName)
                                    .font(.title2)
                                    .fontWeight(.bold)
                                    .foregroundColor(.primary)
                                
                                Text(relationshipBadgeText)
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(AppThemeManager.shared.selectedColor.opacity(0.14))
                                    .foregroundColor(AppThemeManager.shared.selectedColor)
                                    .clipShape(Capsule())
                            }
                            
                            if let name = profile?.displayName,
                               !name.trimmingCharacters(in: .whitespaces).isEmpty,
                               !name.contains("@"),
                               profile?.username != nil,
                               name != profile?.username {
                                Text(name)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                        }
                        
                        Spacer()
                    }
                    .padding(18)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                    )
                    
                    // Profile error if any
                    if let profileError = profileError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(profileError)
                                .font(.subheadline)
                                .foregroundColor(.red)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.12))
                        .cornerRadius(8)
                    }
                    
                    // Shared Colleges Section
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "building.columns")
                                .font(.title3)
                                .foregroundColor(AppThemeManager.shared.selectedColor)
                            
                            Text("My Colleges")
                                .font(.title3)
                                .fontWeight(.semibold)
                            
                            Spacer()
                            
                            if isLoadingColleges {
                                ProgressView()
                                    .controlSize(.small)
                            } else if !isNotConnected && !isSharingDisabled && !sharedColleges.isEmpty {
                                Text("\(sharedColleges.count) college\(sharedColleges.count == 1 ? "" : "s")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        
                        // State Evaluation: Loading, Not Connected, Sharing Disabled, Error, Empty, or Colleges List
                        if isLoadingProfile || isLoadingColleges {
                            VStack(spacing: 12) {
                                ProgressView()
                                Text("Loading colleges...")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                        } else if isNotConnected {
                            VStack(spacing: 12) {
                                Image(systemName: "person.badge.clock")
                                    .font(.system(size: 40))
                                    .foregroundColor(.secondary.opacity(0.8))
                                
                                Text("Connect to view colleges")
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                
                                Text("You are not directly connected with \(displayName). Accept a friend connection to view their shared colleges.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 420)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .padding(.horizontal, 16)
                            .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                        } else if isSharingDisabled || profile?.shareMyColleges == false {
                            // Privacy Disabled State
                            VStack(spacing: 12) {
                                Image(systemName: "lock.shield.fill")
                                    .font(.system(size: 40))
                                    .foregroundColor(.secondary.opacity(0.8))
                                
                                Text("College sharing is turned off")
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                
                                Text("\(displayName) has not enabled college sharing with connected friends. Their private colleges, deadlines, and notes remain private.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 420)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .padding(.horizontal, 16)
                            .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                        } else if let collegesError = collegesError {
                            // Error State
                            VStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.title2)
                                    .foregroundColor(.orange)
                                Text("Unable to load colleges")
                                    .font(.headline)
                                Text(collegesError)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                
                                Button("Try Again") {
                                    Task { await loadData() }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                        } else if sharedColleges.isEmpty {
                            // Empty State (Sharing is ON, but no colleges added yet)
                            VStack(spacing: 10) {
                                Image(systemName: "tray")
                                    .font(.system(size: 34))
                                    .foregroundColor(.secondary)
                                
                                Text("No Colleges Shared Yet")
                                    .font(.headline)
                                
                                Text("\(displayName) hasn't added any colleges to their list yet.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                        } else {
                            // Read-only College Cards List
                            let todayStart = Calendar.current.startOfDay(for: Date())
                            VStack(spacing: 12) {
                                ForEach(sharedColleges) { college in
                                    ReadOnlyCollegeCardView(college: college, todayStart: todayStart)
                                }
                            }
                        }
                    }
                    .padding(18)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                    )
                }
                .padding(20)
            }
            .navigationTitle("Friend Profile")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task { await loadData() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoadingProfile || isLoadingColleges)
                    .help("Refresh Profile")
                }
            }
            .task {
                if let fallback = fallbackProfile {
                    self.profile = fallback
                }
                await loadData()
            }
        }
        .frame(minWidth: 580, minHeight: 480)
    }
    
    private func loadData() async {
        isLoadingProfile = true
        isNotConnected = false
        isSharingDisabled = false
        profileError = nil
        collegesError = nil
        
        do {
            let myUid: UUID?
            if let currentUserId {
                myUid = currentUserId
            } else {
                myUid = try? await GroupsService.currentUserId()
            }
            let fetchedProfile = try await FriendCollegesService.fetchFriendProfile(friendId: friendId)
            await MainActor.run {
                self.profile = fetchedProfile
                self.isLoadingProfile = false
            }
            
            // Do not leak or display sharing preference if users do not have an accepted connection
            if !fetchedProfile.isConnected && friendId != myUid {
                await MainActor.run {
                    self.isNotConnected = true
                    self.sharedColleges = []
                    self.isLoadingColleges = false
                }
                return
            }
            
            if !fetchedProfile.shareMyColleges {
                await MainActor.run {
                    self.isSharingDisabled = true
                    self.sharedColleges = []
                    self.isLoadingColleges = false
                }
                return
            }
            
            await MainActor.run {
                self.isLoadingColleges = true
            }
            
            do {
                let colleges = try await FriendCollegesService.fetchSharedColleges(for: friendId)
                await MainActor.run {
                    self.sharedColleges = colleges
                    self.isLoadingColleges = false
                }
            } catch let err as FriendCollegesError {
                await MainActor.run {
                    self.isLoadingColleges = false
                    if err == .notConnected {
                        self.isNotConnected = true
                        self.sharedColleges = []
                    } else if err == .sharingDisabled {
                        self.isSharingDisabled = true
                        self.sharedColleges = []
                    } else {
                        self.collegesError = err.errorDescription ?? "Failed to load colleges."
                    }
                }
            } catch {
                await MainActor.run {
                    self.isLoadingColleges = false
                    self.collegesError = "Failed to load colleges: \(error.localizedDescription)"
                }
            }
        } catch {
            await MainActor.run {
                self.isLoadingProfile = false
                self.isLoadingColleges = false
                self.profileError = "Could not retrieve friend profile: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Read-Only College Card View for Friend Profile

struct ReadOnlyCollegeCardView: View {
    let college: SharedFriendCollege
    var todayStart: Date = Calendar.current.startOfDay(for: Date())
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top Row: College Name + Badges
            HStack(alignment: .center) {
                Text(college.name)
                    .font(.headline)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                
                Spacer()
                
                HStack(spacing: 6) {
                    if let status = college.progressStatus, !status.isEmpty {
                        ProgressBadge(status: status)
                    }
                    if let commonApp = college.commonAppStatus, !commonApp.isEmpty {
                        CommonAppBadge(status: commonApp)
                    }
                }
            }
            
            Divider()
                .opacity(0.3)
            
            // Dates Row
            HStack(spacing: 24) {
                // Application Opens
                HStack(spacing: 6) {
                    Image(systemName: "calendar.badge.clock")
                        .foregroundColor(.blue)
                        .font(.subheadline)
                        .frame(width: 16)
                    
                    if let openDate = college.appOpenDate {
                        Text("Opens: \(openDate, format: .dateTime.month(.abbreviated).day().year())")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                    } else {
                        Text("Opens: Not specified")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                
                // Application Deadline
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .foregroundColor(college.appDeadline.map { isOverdue($0) ? .red : .primary } ?? .secondary.opacity(0.5))
                        .font(.subheadline)
                        .frame(width: 16)
                    
                    if let deadline = college.appDeadline {
                        Text("Deadline: \(deadline, format: .dateTime.month(.abbreviated).day().year())")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundColor(isOverdue(deadline) ? .red : .primary)
                    } else {
                        Text("Deadline: Not specified")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                
                Spacer()
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(Color(NSColor.windowBackgroundColor).opacity(0.6))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
        )
    }
    
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < todayStart
    }
}
