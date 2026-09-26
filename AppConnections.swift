import SwiftUI
import Supabase

// MARK: - Date Formatting Helpers for Shared Colleges

enum SharedCollegeDateHelper {
    static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        return df
    }()
    
    static func format(_ date: Date) -> String {
        formatter.string(from: date)
    }
    
    static func parse(_ str: String) -> Date? {
        formatter.date(from: str)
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

// MARK: - Connections View

struct ConnectionsView: View {
    @State private var connections: [Connection] = []
    @State private var friendProfiles: [UUID: Profile] = [:]
    @State private var friendCode = ""
    @State private var isConnecting = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    
    var myFriendCode: String {
        AuthViewModel.shared.currentProfile?.friendCode ?? ""
    }
    
    var body: some View {
        List {
            // Your Friend Code Section
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your Friend Code")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Text(myFriendCode.isEmpty ? "Loading..." : myFriendCode)
                            .font(.title3)
                            .fontWeight(.bold)
                            .textSelection(.enabled)
                    }
                    
                    Spacer()
                    
                    Button {
                        if !myFriendCode.isEmpty {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(myFriendCode, forType: .string)
                        }
                    } label: {
                        Label("Copy Code", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .disabled(myFriendCode.isEmpty)
                }
                .padding(.vertical, 4)
            } header: {
                Text("Connect with Friends")
            } footer: {
                Text("Share this code with your college buddy so they can connect with you.")
            }
            
            // Add Friend Section
            Section("Add a Friend") {
                HStack {
                    TextField("Enter Friend Code (e.g. 8a9b2c3d)", text: $friendCode)
                        .textFieldStyle(.roundedBorder)
                    
                    Button("Connect") {
                        Task { await addConnection() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(friendCode.trimmingCharacters(in: .whitespaces).isEmpty || isConnecting)
                }
                
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundColor(.red)
                        .font(.caption)
                }
            }
            
            // My Connections List
            Section("Connections & Shared Pools") {
                if connections.isEmpty && !isLoading {
                    Text("No connections yet. Add a friend using their Friend Code above to start sharing colleges.")
                        .foregroundColor(.secondary)
                        .font(.subheadline)
                        .padding(.vertical, 6)
                } else {
                    ForEach(connections) { conn in
                        NavigationLink(destination: SharedCollegesView(connection: conn)) {
                            HStack(spacing: 12) {
                                Image(systemName: "person.2.circle.fill")
                                    .font(.title2)
                                    .foregroundColor(.accentColor)
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(friendDisplayName(for: conn))
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                    
                                    if let code = friendProfile(for: conn)?.friendCode {
                                        Text("Code: \(code)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                
                                Spacer()
                                
                                Text("View Shared Pool")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .navigationTitle("Shared Colleges")
        .task {
            await fetchConnections()
        }
    }
    
    private func friendProfile(for conn: Connection) -> Profile? {
        let myId = AuthViewModel.shared.currentProfile?.id
        let friendId = conn.user1Id == myId ? conn.user2Id : conn.user1Id
        return friendProfiles[friendId]
    }
    
    private func friendDisplayName(for conn: Connection) -> String {
        if let profile = friendProfile(for: conn) {
            if let username = profile.username, !username.isEmpty {
                return username
            }
            if let name = profile.displayName, !name.isEmpty, !name.contains("@") {
                return name
            }
            return "Friend (\(profile.friendCode))"
        }
        return "Connection \(conn.id?.uuidString.prefix(8) ?? "")"
    }
    
    private func fetchConnections() async {
        isLoading = true
        do {
            connections = try await SupabaseManager.client
                .from("connections")
                .select()
                .execute()
                .value
            
            let myId = AuthViewModel.shared.currentProfile?.id
            var friendIds: [UUID] = []
            for c in connections {
                let fId = c.user1Id == myId ? c.user2Id : c.user1Id
                friendIds.append(fId)
            }
            
            if !friendIds.isEmpty {
                let profiles: [Profile] = try await SupabaseManager.client
                    .from("profiles")
                    .select()
                    .in("id", values: friendIds)
                    .execute()
                    .value
                
                await MainActor.run {
                    for p in profiles {
                        friendProfiles[p.id] = p
                    }
                }
            }
        } catch {
            print("Error fetching connections: \(error)")
        }
        isLoading = false
    }
    
    private func addConnection() async {
        isConnecting = true
        errorMessage = nil
        let trimmedCode = friendCode.trimmingCharacters(in: .whitespaces)
        
        do {
            let friendProfilesFound: [Profile] = try await SupabaseManager.client
                .from("profiles")
                .select()
                .eq("friend_code", value: trimmedCode)
                .execute()
                .value
            
            guard let friend = friendProfilesFound.first else {
                errorMessage = "Friend not found. Please verify the friend code."
                isConnecting = false
                return
            }
            
            let myId = AuthViewModel.shared.currentProfile?.id
            guard let myId = myId, myId != friend.id else {
                errorMessage = "You cannot connect with your own friend code."
                isConnecting = false
                return
            }
            
            let user1 = myId.uuidString < friend.id.uuidString ? myId : friend.id
            let user2 = myId.uuidString < friend.id.uuidString ? friend.id : myId
            
            let newConn = Connection(user1Id: user1, user2Id: user2)
            let inserted: Connection = try await SupabaseManager.client
                .from("connections")
                .insert(newConn)
                .select()
                .single()
                .execute()
                .value
            
            await MainActor.run {
                connections.append(inserted)
                friendProfiles[friend.id] = friend
                friendCode = ""
                isConnecting = false
            }
        } catch {
            errorMessage = error.localizedDescription
            isConnecting = false
        }
    }
}

// MARK: - Shared Colleges View (Single Shared Pool)

struct SharedCollegesView: View {
    let connection: Connection
    
    @State private var sharedColleges: [SharedCollege] = []
    @State private var progressList: [SharedCollegeProgress] = []
    @State private var votesList: [Vote] = []
    @State private var friendProfile: Profile?
    @State private var myColleges: [PrivateCollege] = []
    
    @State private var showingAddCollegeSheet = false
    @State private var editingCollegeForProgress: SharedCollege?
    @State private var collegeToDelete: SharedCollege?
    @State private var showingDeleteConfirm = false
    
    @State private var isLoading = false
    @State private var errorMessage: String?
    
    var myId: UUID? {
        if let id = AuthViewModel.shared.currentProfile?.id {
            return id
        }
        return SupabaseManager.client.auth.currentUser?.id
    }
    
    var friendId: UUID? {
        guard let myId = myId else { return nil }
        return connection.user1Id == myId ? connection.user2Id : connection.user1Id
    }
    
    var friendDisplayName: String {
        if let username = friendProfile?.username, !username.isEmpty {
            return username
        }
        if let name = friendProfile?.displayName, !name.isEmpty, !name.contains("@") {
            return name
        }
        if let code = friendProfile?.friendCode, !code.isEmpty {
            return "Friend (\(code))"
        }
        return "Friend"
    }
    
    var body: some View {
        VStack(spacing: 0) {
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
                    Text("Colleges added here belong to your shared connection with \(friendDisplayName). Both of you see the exact same colleges, dates, and votes, while managing your own personal application progress.")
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
                    ForEach(sharedColleges) { college in
                        SharedCollegeCardView(
                            college: college,
                            friendDisplayName: friendDisplayName,
                            myProgress: getProgress(for: college, userId: myId),
                            friendProgress: getProgress(for: college, userId: friendId),
                            upvotesCount: getVotes(for: college, value: 1),
                            downvotesCount: getVotes(for: college, value: -1),
                            myVote: getMyVote(for: college),
                            onToggleVote: { col, val in
                                Task { await toggleVote(for: col, value: val) }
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
            }
        }
        .navigationTitle("Shared Colleges with \(friendDisplayName)")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAddCollegeSheet = true
                } label: {
                    Label("Add College", systemImage: "plus")
                }
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await fetchSharedCollegesData() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        .task {
            await fetchFriendProfile()
            await fetchSharedCollegesData()
            await fetchMyPrivateColleges()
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
            Text("This will remove this college and all votes from the shared connection list for both you and \(friendDisplayName).")
        }
    }
    
    // MARK: - Data Helpers
    
    private func getProgress(for college: SharedCollege, userId: UUID?) -> SharedCollegeProgress {
        guard let cid = college.id, let uid = userId else {
            return SharedCollegeProgress(sharedCollegeId: college.id ?? UUID(), userId: userId ?? UUID(), appStatus: "Not Started")
        }
        return progressList.first(where: { $0.sharedCollegeId == cid && $0.userId == uid }) ?? SharedCollegeProgress(sharedCollegeId: cid, userId: uid, appStatus: "Not Started")
    }
    
    private func getVotes(for college: SharedCollege, value: Int) -> Int {
        guard let cid = college.id else { return 0 }
        return votesList.filter { $0.sharedCollegeId == cid && $0.voteValue == value }.count
    }
    
    private func getMyVote(for college: SharedCollege) -> Int {
        guard let cid = college.id, let uid = myId else { return 0 }
        return votesList.first(where: { $0.sharedCollegeId == cid && $0.userId == uid })?.voteValue ?? 0
    }
    
    // MARK: - API Calls
    
    private func fetchFriendProfile() async {
        guard let fId = friendId else { return }
        do {
            let profiles: [Profile] = try await SupabaseManager.client
                .from("profiles")
                .select()
                .eq("id", value: fId)
                .execute()
                .value
            
            await MainActor.run {
                self.friendProfile = profiles.first
            }
        } catch {
            print("Error fetching friend profile: \(error)")
        }
    }
    
    private func fetchMyPrivateColleges() async {
        do {
            let priv: [PrivateCollege] = try await SupabaseManager.client
                .from("private_colleges")
                .select()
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
        guard let cid = connection.id else { return }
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
            
            // 2. Fetch all progress entries
            let fetchedProgress: [SharedCollegeProgress] = try await SupabaseManager.client
                .from("shared_college_progress")
                .select()
                .execute()
                .value
            
            // 3. Fetch all votes
            let fetchedVotes: [Vote] = try await SupabaseManager.client
                .from("votes")
                .select()
                .execute()
                .value
            
            await MainActor.run {
                self.sharedColleges = fetchedColleges
                self.progressList = fetchedProgress
                self.votesList = fetchedVotes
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
        guard let cid = connection.id, let uid = myId else { return }
        
        let formattedName = SharedCollege.formatName(title: name, openDate: openDate, deadline: deadline)
        let newSC = SharedCollege(connectionId: cid, name: formattedName, addedBy: uid)
        
        let inserted: SharedCollege = try await SupabaseManager.client
            .from("shared_colleges")
            .insert(newSC)
            .select()
            .single()
            .execute()
            .value
        
        // Save initial progress if provided
        if let scId = inserted.id {
            let payload = SharedCollegeProgress.formatPayload(status: initialStatus, notes: initialNotes)
            let initialProg = SharedCollegeProgress(sharedCollegeId: scId, userId: uid, appStatus: payload)
            
            try? await SupabaseManager.client
                .from("shared_college_progress")
                .upsert(initialProg)
                .execute()
            
            await MainActor.run {
                self.progressList.removeAll(where: { $0.sharedCollegeId == scId && $0.userId == uid })
                self.progressList.append(initialProg)
            }
        }
        
        await MainActor.run {
            withAnimation(.easeInOut(duration: 0.2)) {
                self.sharedColleges.insert(inserted, at: 0)
            }
        }
    }
    
    private func saveMyProgress(for college: SharedCollege, status: String, notes: String?) async throws {
        guard let cid = college.id, let uid = myId else { return }
        
        let payload = SharedCollegeProgress.formatPayload(status: status, notes: notes)
        let prog = SharedCollegeProgress(sharedCollegeId: cid, userId: uid, appStatus: payload)
        
        try await SupabaseManager.client
            .from("shared_college_progress")
            .upsert(prog)
            .execute()
        
        await MainActor.run {
            self.progressList.removeAll(where: { $0.sharedCollegeId == cid && $0.userId == uid })
            self.progressList.append(prog)
        }
    }
    
    private func toggleVote(for college: SharedCollege, value: Int) async {
        guard let cid = college.id, let uid = myId else { return }
        let currentVote = getMyVote(for: college)
        
        do {
            if currentVote == value {
                // Remove vote
                try await SupabaseManager.client
                    .from("votes")
                    .delete()
                    .eq("shared_college_id", value: cid)
                    .eq("user_id", value: uid)
                    .execute()
                
                await MainActor.run {
                    self.votesList.removeAll(where: { $0.sharedCollegeId == cid && $0.userId == uid })
                }
            } else {
                // Upsert new vote
                let newVote = Vote(sharedCollegeId: cid, userId: uid, voteValue: value)
                try await SupabaseManager.client
                    .from("votes")
                    .upsert(newVote)
                    .execute()
                
                await MainActor.run {
                    self.votesList.removeAll(where: { $0.sharedCollegeId == cid && $0.userId == uid })
                    self.votesList.append(newVote)
                }
            }
        } catch {
            print("Error toggling vote: \(error)")
            await MainActor.run {
                self.errorMessage = "Failed to update vote: \(error.localizedDescription)"
            }
        }
    }
    
    private func deleteSharedCollege(_ college: SharedCollege) async {
        guard let cid = college.id else { return }
        do {
            try await SupabaseManager.client
                .from("shared_colleges")
                .delete()
                .eq("id", value: cid)
                .execute()
            
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    self.sharedColleges.removeAll(where: { $0.id == cid })
                    self.progressList.removeAll(where: { $0.sharedCollegeId == cid })
                    self.votesList.removeAll(where: { $0.sharedCollegeId == cid })
                }
            }
        } catch {
            print("Error deleting shared college: \(error)")
            await MainActor.run {
                self.errorMessage = "Failed to remove college: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Shared College Card View (Wide Horizontal Card)

struct SharedCollegeCardView: View {
    let college: SharedCollege
    let friendDisplayName: String
    let myProgress: SharedCollegeProgress
    let friendProgress: SharedCollegeProgress
    let upvotesCount: Int
    let downvotesCount: Int
    let myVote: Int
    
    var onToggleVote: (SharedCollege, Int) -> Void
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
            
            // BOTTOM ROW: Personal Progress (You & Friend) + Votes
            HStack(alignment: .top, spacing: 20) {
                // YOU Section
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("You:")
                            .font(.subheadline)
                            .fontWeight(.bold)
                            .foregroundColor(.primary)
                        
                        ProgressBadge(status: myProgress.status)
                        
                        Button {
                            onEditMyProgress(college)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "pencil")
                                    .font(.system(size: 9))
                                Text("Edit")
                                    .font(.caption2)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12))
                            .cornerRadius(4)
                        }
                        .buttonStyle(.plain)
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
                }
                .frame(minWidth: 260, maxWidth: 380, alignment: .leading)
                
                Divider()
                    .frame(height: 38)
                    .opacity(0.3)
                
                // FRIEND Section
                VStack(alignment: .leading, spacing: 4) {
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
                }
                .frame(minWidth: 260, maxWidth: 380, alignment: .leading)
                
                Spacer()
                
                // VOTES (▲ and ▼)
                HStack(spacing: 8) {
                    Button {
                        onToggleVote(college, 1)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 11, weight: .bold))
                            Text("\(upvotesCount)")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(myVote == 1 ? Color.blue.opacity(0.2) : Color.secondary.opacity(0.12))
                        .foregroundColor(myVote == 1 ? .blue : .primary)
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .help(myVote == 1 ? "Remove upvote" : "Upvote this college")
                    
                    Button {
                        onToggleVote(college, -1)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 11, weight: .bold))
                            Text("\(downvotesCount)")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(myVote == -1 ? Color.red.opacity(0.2) : Color.secondary.opacity(0.12))
                        .foregroundColor(myVote == -1 ? .red : .primary)
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .help(myVote == -1 ? "Remove downvote" : "Downvote this college")
                }
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 14)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.55))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
        )
    }
    
    // Helpers for dates
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < Calendar.current.startOfDay(for: Date())
    }
    
    private func deadlineSupplementary(_ deadline: Date) -> String {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let components = calendar.dateComponents([.day], from: startOfToday, to: startOfDeadline)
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
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let days = calendar.dateComponents([.day], from: startOfToday, to: startOfDeadline).day ?? 0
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
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfOpen = calendar.startOfDay(for: openDate)
        let components = calendar.dateComponents([.day], from: startOfToday, to: startOfOpen)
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
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfOpen = calendar.startOfDay(for: openDate)
        let days = calendar.dateComponents([.day], from: startOfToday, to: startOfOpen).day ?? 0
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
                            if let col = availablePrivateColleges.first(where: { $0.id == newId }) {
                                collegeName = col.name
                                if let open = col.appOpenDate {
                                    hasOpenDate = true
                                    appOpenDate = open
                                }
                                if let deadline = col.appDeadline {
                                    hasDeadline = true
                                    appDeadline = deadline
                                }
                                if let status = col.progressStatus {
                                    myInitialStatus = status
                                }
                                if let notes = col.notes {
                                    myInitialNotes = notes
                                }
                            }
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
