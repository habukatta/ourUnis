import SwiftUI
import Supabase

// MARK: - My Colleges View

struct MyCollegesView: View {
    @State private var colleges: [PrivateCollege] = []
    @State private var showingAddCollege = false
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var searchText = ""
    @State private var filterProgress: String = "All"
    @State private var selectedCollege: PrivateCollege? = nil
    
    var filteredColleges: [PrivateCollege] {
        colleges.filter { college in
            let matchesSearch = searchText.isEmpty || college.name.localizedCaseInsensitiveContains(searchText)
            let matchesFilter = filterProgress == "All" || college.progressStatus == filterProgress
            return matchesSearch && matchesFilter
        }
    }
    
    var body: some View {
        SwiftUI.Group {
            if let college = selectedCollege {
                CollegeDetailView(
                    college: college,
                    onUpdate: { updated in
                        try await updateCollege(updated)
                        await MainActor.run {
                            self.selectedCollege = updated
                        }
                    },
                    onDelete: { toDelete in
                        await deleteCollege(toDelete)
                    },
                    onBack: {
                        withAnimation(AppMotion.quick) {
                            self.selectedCollege = nil
                        }
                    }
                )
                .id(college.id)
            } else {
                VStack(spacing: 0) {
                    DetailTabHeader(title: "My Colleges") {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("Search colleges...", text: $searchText)
                                .textFieldStyle(.plain)
                                .frame(width: 170)
                            if !searchText.isEmpty {
                                Button {
                                    searchText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
                        )
                        
                        Button {
                            Task { await fetchColleges() }
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isLoading)
                        
                        Button {
                            showingAddCollege = true
                        } label: {
                            Label("Add College", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                
                if let errorMessage = errorMessage {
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
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.12))
                }
                
                if colleges.isEmpty && !isLoading {
                    VStack(spacing: 18) {
                        Image(systemName: "building.columns")
                            .font(.system(size: 54))
                            .foregroundColor(.secondary)
                        Text("No Colleges Added Yet")
                            .font(.title2)
                            .fontWeight(.semibold)
                        Text("Keep track of your applications, opening dates, deadlines, Common App status, and requirement checklists in one place.")
                            .font(.body)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                        Button {
                            showingAddCollege = true
                        } label: {
                            Label("Add Your First College", systemImage: "plus")
                                .padding(.horizontal, 4)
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
                        ForEach(filteredColleges) { college in
                            Button {
                                withAnimation(AppMotion.quick) {
                                    selectedCollege = college
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    CollegeRowView(college: college, todayStart: todayStart)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundColor(.secondary.opacity(0.6))
                                }
                            }
                            .buttonStyle(.plain)
                            .id(college.id)
                            .contextMenu {
                                Button(role: .destructive) {
                                    Task { _ = await deleteCollege(college) }
                                } label: {
                                    Label("Delete College", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                }
                }
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .task {
            await fetchColleges()
        }
        .sheet(isPresented: $showingAddCollege) {
            AddCollegeView { newCollege in
                try await addCollege(newCollege)
            }
        }
    }
    
    private func fetchColleges() async {
        isLoading = true
        errorMessage = nil
        do {
            guard let userId = await resolveUserId() else {
                throw NSError(
                    domain: "AppColleges",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "Unable to verify your signed-in account."]
                )
            }
            let fetched: [PrivateCollege] = try await SupabaseManager.client
                .from("private_colleges")
                .select()
                .eq("user_id", value: userId)
                .order("created_at", ascending: false)
                .execute()
                .value
            
            await MainActor.run {
                self.colleges = fetched
                self.isLoading = false
            }
        } catch {
            print("Error fetching colleges: \(error)")
            await MainActor.run {
                self.errorMessage = "Failed to load colleges: \(error.localizedDescription)"
                self.isLoading = false
            }
        }
    }
    
    private func resolveUserId() async -> UUID? {
        if let id = AuthViewModel.shared.currentProfile?.id ?? SupabaseManager.client.auth.currentUser?.id {
            return id
        }
        if let session = try? await SupabaseManager.client.auth.session, !session.isExpired {
            return session.user.id
        }
        if let user = try? await SupabaseManager.client.auth.user() {
            return user.id
        }
        return nil
    }
    
    private func addCollege(_ college: PrivateCollege) async throws {
        var collegeToInsert = college
        if collegeToInsert.userId == nil {
            guard let userId = await resolveUserId() else {
                throw NSError(
                    domain: "AppColleges",
                    code: 401,
                    userInfo: [NSLocalizedDescriptionKey: "You must be signed in to add a college."]
                )
            }
            collegeToInsert.userId = userId
        }
        
        let inserted: PrivateCollege = try await SupabaseManager.client
            .from("private_colleges")
            .insert(collegeToInsert)
            .select()
            .single()
            .execute()
            .value
        
        await MainActor.run {
            withAnimation(AppMotion.quick) {
                self.colleges.insert(inserted, at: 0)
            }
        }
    }
    
    private func updateCollege(_ college: PrivateCollege) async throws {
        let id = college.id
        guard let userId = await resolveUserId() else {
            throw NSError(
                domain: "AppColleges",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Unable to verify your signed-in account."]
            )
        }
        
        let previousIndex = colleges.firstIndex(where: { $0.id == id })
        let previousCollege = previousIndex.map { colleges[$0] }
        
        // Optimistic UI update
        await MainActor.run {
            errorMessage = nil
            if let index = previousIndex {
                colleges[index] = college
            }
        }
        
        let payload = PrivateCollegeMutableUpdate(from: college)
        
        do {
            let updatedRows: [PrivateCollege] = try await SupabaseManager.client
                .from("private_colleges")
                .update(payload)
                .eq("id", value: id)
                .eq("user_id", value: userId)
                .select()
                .execute()
                .value
            
            guard let updated = updatedRows.first else {
                throw NSError(
                    domain: "AppColleges",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "College could not be updated (not found or permission denied)."]
                )
            }
            
            await MainActor.run {
                if let index = colleges.firstIndex(where: { $0.id == id }) {
                    colleges[index] = updated
                }
            }
        } catch {
            // Rollback optimistic update on failure or 0 affected rows
            await MainActor.run {
                if let index = colleges.firstIndex(where: { $0.id == id }), let previousCollege {
                    colleges[index] = previousCollege
                }
                errorMessage = "Failed to update college: \(error.localizedDescription)"
            }
            throw error
        }
    }
    
    @discardableResult
    private func deleteCollege(_ college: PrivateCollege) async -> Bool {
        let id = college.id
        guard let userId = await resolveUserId() else {
            await MainActor.run {
                errorMessage = "Unable to verify your signed-in account."
            }
            return false
        }
        
        let snapshot: (index: Int, item: PrivateCollege)? = await MainActor.run {
            errorMessage = nil
            guard let index = colleges.firstIndex(where: { $0.id == id }) else { return nil }
            let existing = colleges[index]
            withAnimation(AppMotion.quick) {
                colleges.remove(at: index)
            }
            return (index, existing)
        }
        
        do {
            let deletedRows: [PrivateCollege] = try await SupabaseManager.client
                .from("private_colleges")
                .delete()
                .eq("id", value: id)
                .eq("user_id", value: userId)
                .select()
                .execute()
                .value
            
            guard !deletedRows.isEmpty else {
                throw NSError(
                    domain: "AppColleges",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "College could not be deleted (not found or permission denied)."]
                )
            }
            return true
        } catch {
            print("Error deleting college: \(error)")
            // Rollback optimistic removal on failure or 0 affected rows
            await MainActor.run {
                if let snapshot, !colleges.contains(where: { $0.id == id }) {
                    withAnimation(AppMotion.quick) {
                        colleges.insert(snapshot.item, at: min(snapshot.index, colleges.count))
                    }
                }
                errorMessage = "Failed to delete college: \(error.localizedDescription)"
            }
            return false
        }
    }
}

private nonisolated final class CachedDateOnlyFormatter: @unchecked Sendable {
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
}

private nonisolated struct PrivateCollegeMutableUpdate: Encodable, Sendable {
    private static let dateOnlyFormatter = CachedDateOnlyFormatter()
    
    let name: String
    let appOpenDate: Date?
    let appDeadline: Date?
    let commonAppStatus: String?
    let progressStatus: String?
    let requirements: String?
    let notes: String?
    
    enum CodingKeys: String, CodingKey {
        case name
        case appOpenDate = "app_open_date"
        case appDeadline = "app_deadline"
        case commonAppStatus = "common_app_status"
        case progressStatus = "progress_status"
        case requirements
        case notes
    }
    
    init(from college: PrivateCollege) {
        self.name = college.name
        self.appOpenDate = college.appOpenDate
        self.appDeadline = college.appDeadline
        self.commonAppStatus = college.commonAppStatus
        self.progressStatus = college.progressStatus
        self.requirements = college.requirements
        self.notes = college.notes
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        
        if let appOpenDate {
            try container.encode(Self.dateOnlyFormatter.string(from: appOpenDate), forKey: .appOpenDate)
        } else {
            try container.encodeNil(forKey: .appOpenDate)
        }
        
        if let appDeadline {
            try container.encode(Self.dateOnlyFormatter.string(from: appDeadline), forKey: .appDeadline)
        } else {
            try container.encodeNil(forKey: .appDeadline)
        }
        
        if let commonAppStatus {
            try container.encode(commonAppStatus, forKey: .commonAppStatus)
        } else {
            try container.encodeNil(forKey: .commonAppStatus)
        }
        
        if let progressStatus {
            try container.encode(progressStatus, forKey: .progressStatus)
        } else {
            try container.encodeNil(forKey: .progressStatus)
        }
        
        if let requirements {
            try container.encode(requirements, forKey: .requirements)
        } else {
            try container.encodeNil(forKey: .requirements)
        }
        
        if let notes {
            try container.encode(notes, forKey: .notes)
        } else {
            try container.encodeNil(forKey: .notes)
        }
    }
}

// MARK: - College Row View (List Card)

struct CollegeRowView: View {
    let college: PrivateCollege
    var todayStart: Date = Calendar.current.startOfDay(for: Date())
    
    var reqSummary: (completed: Int, total: Int)? {
        let items = RequirementItem.parse(college.requirements)
        guard !items.isEmpty else { return nil }
        let completed = items.filter { $0.isCompleted }.count
        return (completed, items.count)
    }
    
    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            // LEFT COLUMN: College Identity (Name + Badges)
            VStack(alignment: .leading, spacing: 6) {
                Text(college.name)
                    .font(.title3)
                    .fontWeight(.bold)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                
                HStack(spacing: 6) {
                    if let status = college.progressStatus, !status.isEmpty {
                        ProgressBadge(status: status)
                    }
                    if let commonApp = college.commonAppStatus, !commonApp.isEmpty {
                        CommonAppBadge(status: commonApp)
                    }
                }
            }
            .frame(minWidth: 220, maxWidth: 300, alignment: .leading)
            
            Divider()
                .frame(height: 48)
                .opacity(0.4)
            
            // MIDDLE COLUMN: Application Dates (Opening Date & Deadline)
            VStack(alignment: .leading, spacing: 6) {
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
            .frame(minWidth: 280, maxWidth: 360, alignment: .leading)
            
            Divider()
                .frame(height: 48)
                .opacity(0.4)
            
            // RIGHT COLUMN: Requirements Completion & Notes Preview
            VStack(alignment: .leading, spacing: 6) {
                if let summary = reqSummary {
                    HStack(spacing: 5) {
                        Image(systemName: summary.completed == summary.total ? "checkmark.circle.fill" : "checklist")
                            .foregroundColor(summary.completed == summary.total ? .green : .blue)
                            .font(.subheadline)
                        Text("\(summary.completed) of \(summary.total) requirements")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                    }
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "checklist")
                            .foregroundColor(.secondary.opacity(0.5))
                            .font(.subheadline)
                        Text("No requirements defined")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                
                if let notes = college.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "note.text")
                            .foregroundColor(.secondary)
                            .font(.caption)
                            .padding(.top, 1)
                        Text(notes.replacingOccurrences(of: "\n", with: " "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                } else {
                    Text("No notes")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.7))
                }
            }
            .frame(minWidth: 200, alignment: .leading)
            
            Spacer(minLength: 8)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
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

// MARK: - Badges

struct ProgressBadge: View {
    let status: String
    
    var color: Color {
        switch status {
        case "Not Started": return .secondary
        case "In Progress": return .blue
        case "Ready to Submit": return .orange
        case "Submitted": return .purple
        case "Accepted": return .green
        case "Deferred", "Waitlisted": return .yellow
        case "Declined", "Withdrawn": return .red
        default: return .secondary
        }
    }
    
    var iconName: String {
        switch status {
        case "Not Started": return "circle"
        case "In Progress": return "clock.fill"
        case "Ready to Submit": return "arrow.up.circle.fill"
        case "Submitted": return "checkmark.circle.fill"
        case "Accepted": return "star.fill"
        case "Deferred": return "pause.circle.fill"
        case "Waitlisted": return "list.bullet.clipboard"
        case "Declined": return "xmark.circle.fill"
        case "Withdrawn": return "arrow.uturn.backward"
        default: return "tag.fill"
        }
    }
    
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 9, weight: .bold))
            Text(status)
                .font(.caption)
                .fontWeight(.semibold)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.15))
        .foregroundColor(color)
        .clipShape(Capsule())
    }
}

struct CommonAppBadge: View {
    let status: String
    
    var isOnCommonApp: Bool {
        status != "Not on Common App"
    }
    
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isOnCommonApp ? "doc.text.fill" : "doc.text")
                .font(.system(size: 9))
            Text(status == "On Common App" ? "Common App" : status)
                .font(.caption)
                .fontWeight(.medium)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(isOnCommonApp ? Color.indigo.opacity(0.14) : Color.secondary.opacity(0.12))
        .foregroundColor(isOnCommonApp ? .indigo : .secondary)
        .clipShape(Capsule())
    }
}

// MARK: - College Detail View

struct CollegeDetailView: View {
    @State var college: PrivateCollege
    var onUpdate: (PrivateCollege) async throws -> Void
    var onDelete: (PrivateCollege) async -> Bool
    var onBack: (() -> Void)? = nil
    
    @State private var showingEditSheet = false
    @State private var showingDeleteConfirm = false
    @State private var isUpdating = false
    @State private var errorMessage: String? = nil
    @State private var newRequirementTitle = ""
    @Environment(\.dismiss) private var dismiss
    
    var requirementsList: [RequirementItem] {
        RequirementItem.parse(college.requirements)
    }
    
    var body: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: college.name, backTitle: "My Colleges", onBack: onBack) {
                Button {
                    showingEditSheet = true
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            
            ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Header card
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(college.name)
                            .font(.system(size: 28, weight: .bold))
                            .foregroundColor(.primary)
                        
                        HStack(spacing: 10) {
                            if let status = college.progressStatus, !status.isEmpty {
                                ProgressBadge(status: status)
                            }
                            if let commonApp = college.commonAppStatus, !commonApp.isEmpty {
                                CommonAppBadge(status: commonApp)
                            }
                        }
                    }
                    
                    Spacer()
                    
                    Button {
                        showingEditSheet = true
                    } label: {
                        Label("Edit College", systemImage: "pencil")
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .padding(18)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                        Text(errorMessage)
                            .font(.body)
                            .foregroundColor(.red)
                    }
                    .padding(12)
                    .background(Color.red.opacity(0.12))
                    .cornerRadius(8)
                }
                
                // Key Dates Section (Always shows entered dates)
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar")
                            .font(.title3)
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                        Text("Application Timeline")
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                    
                    HStack(spacing: 20) {
                        // Opening Date
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Application Opens")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            if let openDate = college.appOpenDate {
                                Text(openDate, format: .dateTime.month(.wide).day().year())
                                    .font(.title3)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.primary)
                                
                                Text(openDateCountdownText(for: openDate))
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .foregroundColor(openDateStatusColor(openDate))
                            } else {
                                Text("Not specified")
                                    .font(.body)
                                    .foregroundColor(.secondary)
                                Text("No opening date set yet")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(NSColor.windowBackgroundColor))
                        .cornerRadius(10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                        
                        // Deadline
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Application Deadline")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            if let deadline = college.appDeadline {
                                Text(deadline, format: .dateTime.month(.wide).day().year())
                                    .font(.title3)
                                    .fontWeight(.semibold)
                                    .foregroundColor(isOverdue(deadline) ? .red : .primary)
                                
                                Text(deadlineCountdownText(for: deadline))
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .foregroundColor(isOverdue(deadline) ? .red : .blue)
                            } else {
                                Text("Not specified")
                                    .font(.body)
                                    .foregroundColor(.secondary)
                                Text("No deadline set yet")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(NSColor.windowBackgroundColor))
                        .cornerRadius(10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                    }
                }
                .padding(18)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Status & Common App Section
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "flag.fill")
                            .font(.title3)
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                        Text("Application Status & Method")
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                    
                    HStack(spacing: 24) {
                        HStack(spacing: 12) {
                            Text("Progress:")
                                .font(.body)
                                .foregroundColor(.secondary)
                            
                            Picker("", selection: Binding(
                                get: { college.progressStatus ?? "Not Started" },
                                set: { newStatus in
                                    Task { await updateProgressStatus(newStatus) }
                                }
                            )) {
                                ForEach(CollegeProgressStatus.allCases) { s in
                                    Text(s.rawValue).tag(s.rawValue)
                                }
                            }
                            .frame(width: 190)
                        }
                        
                        HStack(spacing: 12) {
                            Text("Common App:")
                                .font(.body)
                                .foregroundColor(.secondary)
                            
                            Picker("", selection: Binding(
                                get: { college.commonAppStatus ?? "On Common App" },
                                set: { newStatus in
                                    Task { await updateCommonAppStatus(newStatus) }
                                }
                            )) {
                                ForEach(CommonAppOption.allCases) { opt in
                                    Text(opt.rawValue).tag(opt.rawValue)
                                }
                            }
                            .frame(width: 230)
                        }
                        
                        Spacer()
                    }
                }
                .padding(18)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Requirements Checklist Section
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        HStack(spacing: 8) {
                            Image(systemName: "checklist")
                                .font(.title3)
                                .foregroundColor(AppThemeManager.shared.selectedColor)
                            Text("Requirements & Checklist")
                                .font(.title3)
                                .fontWeight(.semibold)
                        }
                        
                        Spacer()
                        
                        let items = requirementsList
                        if !items.isEmpty {
                            let completed = items.filter { $0.isCompleted }.count
                            Text("\(completed) of \(items.count) completed")
                                .font(.subheadline)
                                .fontWeight(.medium)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    let items = requirementsList
                    if items.isEmpty {
                        VStack(spacing: 10) {
                            Text("No requirements defined yet.")
                                .font(.body)
                                .foregroundColor(.secondary)
                            
                            Button("Load Standard College Checklist") {
                                Task { await insertDefaultRequirements() }
                            }
                            .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                HStack(spacing: 10) {
                                    Button {
                                        Task { await toggleRequirement(at: index) }
                                    } label: {
                                        Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                                            .font(.title2)
                                            .foregroundColor(item.isCompleted ? .blue : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                    
                                    Text(item.title)
                                        .font(.body)
                                        .strikethrough(item.isCompleted)
                                        .foregroundColor(item.isCompleted ? .secondary : .primary)
                                    
                                    Spacer()
                                    
                                    Button {
                                        Task { await removeRequirement(at: index) }
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove requirement")
                                }
                                .padding(.vertical, 4)
                                .padding(.horizontal, 8)
                                .background(Color(NSColor.windowBackgroundColor).opacity(0.4))
                                .cornerRadius(6)
                            }
                        }
                    }
                    
                    Divider()
                        .padding(.vertical, 4)
                    
                    // Quick add requirement item
                    HStack(spacing: 10) {
                        TextField("New requirement", text: $newRequirementTitle, prompt: Text("e.g. 2 Teacher Recommendations, Supplemental Essay"))
                            .textFieldStyle(.roundedBorder)
                            .font(.body)
                        
                        Button("Add Item") {
                            Task { await addSingleRequirement() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(newRequirementTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding(18)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Notes Section (Always shows user notes)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "note.text")
                            .font(.title3)
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                        Text("Notes & Details")
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                    
                    if let notes = college.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(notes)
                            .font(.body)
                            .lineSpacing(4)
                            .foregroundColor(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .background(Color(NSColor.windowBackgroundColor))
                            .cornerRadius(8)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("No notes added yet.")
                                .font(.body)
                                .foregroundColor(.secondary)
                            Text("Click 'Edit College' above to record campus tour impressions, interview schedules, portal passwords, or admissions contacts.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.windowBackgroundColor).opacity(0.5))
                        .cornerRadius(8)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Bottom Delete College button
                HStack {
                    Spacer()
                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("Delete College", systemImage: "trash")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
                .padding(.top, 8)
            }
            .padding(20)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .sheet(isPresented: $showingEditSheet) {
            EditCollegeView(college: college) { updated in
                try await onUpdate(updated)
                self.college = updated
            }
        }
        .confirmationDialog(
            "Delete \(college.name)?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete College", role: .destructive) {
                Task {
                    let deleted = await onDelete(college)
                    if deleted {
                        if let onBack {
                            onBack()
                        } else {
                            dismiss()
                        }
                    } else {
                        errorMessage = "Failed to delete \(college.name). Please try again."
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently remove \(college.name) from your private colleges list.")
        }
    }
    
    private func updateProgressStatus(_ newStatus: String) async {
        let previous = college
        var updated = college
        updated.progressStatus = newStatus
        self.college = updated
        self.errorMessage = nil
        do {
            try await onUpdate(updated)
        } catch {
            self.college = previous
            errorMessage = "Failed to update status: \(error.localizedDescription)"
        }
    }
    
    private func updateCommonAppStatus(_ newStatus: String) async {
        let previous = college
        var updated = college
        updated.commonAppStatus = newStatus
        self.college = updated
        self.errorMessage = nil
        do {
            try await onUpdate(updated)
        } catch {
            self.college = previous
            errorMessage = "Failed to update Common App status: \(error.localizedDescription)"
        }
    }
    
    private func toggleRequirement(at index: Int) async {
        var items = requirementsList
        guard index < items.count else { return }
        items[index].isCompleted.toggle()
        let previous = college
        var updated = college
        updated.requirements = RequirementItem.format(items)
        self.college = updated
        self.errorMessage = nil
        do {
            try await onUpdate(updated)
        } catch {
            self.college = previous
            errorMessage = "Failed to save checklist: \(error.localizedDescription)"
        }
    }
    
    private func removeRequirement(at index: Int) async {
        var items = requirementsList
        guard index < items.count else { return }
        items.remove(at: index)
        let previous = college
        var updated = college
        updated.requirements = items.isEmpty ? nil : RequirementItem.format(items)
        self.college = updated
        self.errorMessage = nil
        do {
            try await onUpdate(updated)
        } catch {
            self.college = previous
            errorMessage = "Failed to update requirements: \(error.localizedDescription)"
        }
    }
    
    private func addSingleRequirement() async {
        let trimmed = newRequirementTitle.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var items = requirementsList
        items.append(RequirementItem(title: trimmed, isCompleted: false))
        let previous = college
        let previousInput = newRequirementTitle
        var updated = college
        updated.requirements = RequirementItem.format(items)
        self.college = updated
        self.newRequirementTitle = ""
        self.errorMessage = nil
        do {
            try await onUpdate(updated)
        } catch {
            self.college = previous
            self.newRequirementTitle = previousInput
            errorMessage = "Failed to add requirement: \(error.localizedDescription)"
        }
    }
    
    private func insertDefaultRequirements() async {
        let defaults = [
            RequirementItem(title: "Official High School Transcript", isCompleted: false),
            RequirementItem(title: "Common App / Personal Essay", isCompleted: false),
            RequirementItem(title: "Supplemental Essays", isCompleted: false),
            RequirementItem(title: "Teacher Recommendations", isCompleted: false),
            RequirementItem(title: "Counselor Recommendation", isCompleted: false),
            RequirementItem(title: "SAT / ACT Scores (if submitting)", isCompleted: false),
            RequirementItem(title: "FAFSA & CSS Profile", isCompleted: false)
        ]
        let previous = college
        var updated = college
        updated.requirements = RequirementItem.format(defaults)
        self.college = updated
        self.errorMessage = nil
        do {
            try await onUpdate(updated)
        } catch {
            self.college = previous
            errorMessage = "Failed to load requirements template: \(error.localizedDescription)"
        }
    }
    
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < Calendar.current.startOfDay(for: Date())
    }
    
    private func deadlineCountdownText(for date: Date) -> String {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfDeadline = calendar.startOfDay(for: date)
        let components = calendar.dateComponents([.day], from: startOfToday, to: startOfDeadline)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "Overdue by \(abs(days)) day\(abs(days) == 1 ? "" : "s")"
        } else if days == 0 {
            return "Due today!"
        } else if days == 1 {
            return "Due tomorrow"
        } else {
            return "\(days) days remaining"
        }
    }
    
    private func openDateCountdownText(for date: Date) -> String {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfOpen = calendar.startOfDay(for: date)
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
    
    private func openDateStatusColor(_ date: Date) -> Color {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfOpen = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: startOfToday, to: startOfOpen).day ?? 0
        return days <= 0 ? .green : .secondary
    }
}

// MARK: - Add College View

struct AddCollegeView: View {
    @State private var name = ""
    @State private var hasAppOpenDate = false
    @State private var appOpenDate = Date()
    @State private var hasAppDeadline = false
    @State private var appDeadline = Calendar.current.date(byAdding: .month, value: 2, to: Date()) ?? Date()
    @State private var commonAppStatus = "On Common App"
    @State private var progressStatus = "Not Started"
    @State private var requirementsText = ""
    @State private var notes = ""
    @State private var isSaving = false
    @State private var errorMessage: String? = nil
    
    @Environment(\.dismiss) private var dismiss
    var onSave: (PrivateCollege) async throws -> Void
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(errorMessage)
                                .font(.callout)
                                .foregroundColor(.red)
                        }
                    }
                }
                
                Section("College Information") {
                    TextField("College Name", text: $name, prompt: Text("e.g. Stanford University"))
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                }
                
                Section("Application Status") {
                    Picker("Progress Status", selection: $progressStatus) {
                        ForEach(CollegeProgressStatus.allCases) { s in
                            Text(s.rawValue).tag(s.rawValue)
                        }
                    }
                    
                    Picker("Common App", selection: $commonAppStatus) {
                        ForEach(CommonAppOption.allCases) { opt in
                            Text(opt.rawValue).tag(opt.rawValue)
                        }
                    }
                }
                
                Section("Application Dates") {
                    Toggle("Set Opening Date", isOn: $hasAppOpenDate)
                    if hasAppOpenDate {
                        DatePicker("Opens", selection: $appOpenDate, displayedComponents: [.date])
                    }
                    
                    Toggle("Set Deadline", isOn: $hasAppDeadline)
                    if hasAppDeadline {
                        DatePicker("Deadline", selection: $appDeadline, displayedComponents: [.date])
                    }
                }
                
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        TextEditor(text: $requirementsText)
                            .frame(minHeight: 110)
                            .font(.system(.body, design: .monospaced))
                            .overlay(alignment: .topLeading) {
                                if requirementsText.isEmpty {
                                    Text("[ ] Official High School Transcript\n[ ] Personal Essay\n[ ] Letters of Recommendation")
                                        .foregroundColor(Color(NSColor.placeholderTextColor))
                                        .font(.system(.body, design: .monospaced))
                                        .padding(.top, 8)
                                        .padding(.leading, 5)
                                        .allowsHitTesting(false)
                                }
                            }
                        
                        Button("Load Standard College Checklist") {
                            requirementsText = """
                            [ ] Official High School Transcript
                            [ ] Personal Essay
                            [ ] Supplemental Essays
                            [ ] Letters of Recommendation
                            [ ] SAT / ACT Scores
                            [ ] Financial Aid / FAFSA
                            """
                        }
                        .font(.caption)
                    }
                } header: {
                    Text("Requirements / Checklist")
                } footer: {
                    Text("Format each line with [ ] or [x] to create an interactive checklist.")
                }
                
                Section("Notes & Information") {
                    VStack(alignment: .leading, spacing: 6) {
                        TextEditor(text: $notes)
                            .frame(minHeight: 90)
                            .font(.body)
                            .overlay(alignment: .topLeading) {
                                if notes.isEmpty {
                                    Text("Add campus notes, interview dates, portal logins, contacts...")
                                        .foregroundColor(Color(NSColor.placeholderTextColor))
                                        .font(.body)
                                        .padding(.top, 8)
                                        .padding(.leading, 5)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add College")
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
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Saving college...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 520, minHeight: 560)
    }
    
    private func handleSave() async {
        isSaving = true
        errorMessage = nil
        
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else {
            errorMessage = "College name is required."
            isSaving = false
            return
        }
        
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReqs = requirementsText.trimmingCharacters(in: .whitespacesAndNewlines)
        
        let newCollege = PrivateCollege(
            name: trimmedName,
            appOpenDate: hasAppOpenDate ? appOpenDate : nil,
            appDeadline: hasAppDeadline ? appDeadline : nil,
            commonAppStatus: commonAppStatus,
            progressStatus: progressStatus,
            requirements: trimmedReqs.isEmpty ? nil : trimmedReqs,
            notes: trimmedNotes.isEmpty ? nil : trimmedNotes
        )
        
        do {
            try await onSave(newCollege)
            dismiss()
        } catch {
            errorMessage = "Failed to save: \(error.localizedDescription)"
            isSaving = false
        }
    }
}

// MARK: - Edit College View

struct EditCollegeView: View {
    let college: PrivateCollege
    var onSave: (PrivateCollege) async throws -> Void
    
    @State private var name: String
    @State private var hasAppOpenDate: Bool
    @State private var appOpenDate: Date
    @State private var hasAppDeadline: Bool
    @State private var appDeadline: Date
    @State private var commonAppStatus: String
    @State private var progressStatus: String
    @State private var requirementsText: String
    @State private var notes: String
    @State private var isSaving = false
    @State private var errorMessage: String? = nil
    
    @Environment(\.dismiss) private var dismiss
    
    init(college: PrivateCollege, onSave: @escaping (PrivateCollege) async throws -> Void) {
        self.college = college
        self.onSave = onSave
        _name = State(initialValue: college.name)
        _hasAppOpenDate = State(initialValue: college.appOpenDate != nil)
        _appOpenDate = State(initialValue: college.appOpenDate ?? Date())
        _hasAppDeadline = State(initialValue: college.appDeadline != nil)
        _appDeadline = State(initialValue: college.appDeadline ?? Date())
        _commonAppStatus = State(initialValue: college.commonAppStatus ?? "On Common App")
        _progressStatus = State(initialValue: college.progressStatus ?? "Not Started")
        _requirementsText = State(initialValue: college.requirements ?? "")
        _notes = State(initialValue: college.notes ?? "")
    }
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(errorMessage)
                                .font(.callout)
                                .foregroundColor(.red)
                        }
                    }
                }
                
                Section("College Information") {
                    TextField("College Name", text: $name, prompt: Text("e.g. Stanford University"))
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                }
                
                Section("Application Status") {
                    Picker("Progress Status", selection: $progressStatus) {
                        ForEach(CollegeProgressStatus.allCases) { s in
                            Text(s.rawValue).tag(s.rawValue)
                        }
                    }
                    
                    Picker("Common App", selection: $commonAppStatus) {
                        ForEach(CommonAppOption.allCases) { opt in
                            Text(opt.rawValue).tag(opt.rawValue)
                        }
                    }
                }
                
                Section("Application Dates") {
                    Toggle("Set Opening Date", isOn: $hasAppOpenDate)
                    if hasAppOpenDate {
                        DatePicker("Opens", selection: $appOpenDate, displayedComponents: [.date])
                    }
                    
                    Toggle("Set Deadline", isOn: $hasAppDeadline)
                    if hasAppDeadline {
                        DatePicker("Deadline", selection: $appDeadline, displayedComponents: [.date])
                    }
                }
                
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        TextEditor(text: $requirementsText)
                            .frame(minHeight: 110)
                            .font(.system(.body, design: .monospaced))
                            .overlay(alignment: .topLeading) {
                                if requirementsText.isEmpty {
                                    Text("[ ] Official High School Transcript\n[ ] Personal Essay\n[ ] Letters of Recommendation")
                                        .foregroundColor(Color(NSColor.placeholderTextColor))
                                        .font(.system(.body, design: .monospaced))
                                        .padding(.top, 8)
                                        .padding(.leading, 5)
                                        .allowsHitTesting(false)
                                }
                            }
                        
                        Button("Load Standard College Checklist") {
                            if requirementsText.isEmpty {
                                requirementsText = """
                                [ ] Official High School Transcript
                                [ ] Personal Essay
                                [ ] Supplemental Essays
                                [ ] Letters of Recommendation
                                [ ] SAT / ACT Scores
                                [ ] Financial Aid / FAFSA
                                """
                            }
                        }
                        .font(.caption)
                    }
                } header: {
                    Text("Requirements / Checklist")
                } footer: {
                    Text("Format each line with [ ] or [x] to create an interactive checklist.")
                }
                
                Section("Notes & Information") {
                    VStack(alignment: .leading, spacing: 6) {
                        TextEditor(text: $notes)
                            .frame(minHeight: 90)
                            .font(.body)
                            .overlay(alignment: .topLeading) {
                                if notes.isEmpty {
                                    Text("Add campus notes, interview dates, portal logins, contacts...")
                                        .foregroundColor(Color(NSColor.placeholderTextColor))
                                        .font(.body)
                                        .padding(.top, 8)
                                        .padding(.leading, 5)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit College")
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
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Updating college...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 520, minHeight: 560)
    }
    
    private func handleSave() async {
        isSaving = true
        errorMessage = nil
        
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else {
            errorMessage = "College name is required."
            isSaving = false
            return
        }
        
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReqs = requirementsText.trimmingCharacters(in: .whitespacesAndNewlines)
        
        var updated = college
        updated.name = trimmedName
        updated.appOpenDate = hasAppOpenDate ? appOpenDate : nil
        updated.appDeadline = hasAppDeadline ? appDeadline : nil
        updated.commonAppStatus = commonAppStatus
        updated.progressStatus = progressStatus
        updated.requirements = trimmedReqs.isEmpty ? nil : trimmedReqs
        updated.notes = trimmedNotes.isEmpty ? nil : trimmedNotes
        
        do {
            try await onSave(updated)
            dismiss()
        } catch {
            errorMessage = "Failed to update: \(error.localizedDescription)"
            isSaving = false
        }
    }
}
