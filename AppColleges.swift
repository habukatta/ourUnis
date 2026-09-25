import SwiftUI
import Supabase

struct MyCollegesView: View {
    @State private var colleges: [PrivateCollege] = []
    @State private var showingAddCollege = false
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    @State private var searchText = ""
    @State private var filterProgress: String = "All"
    
    var filteredColleges: [PrivateCollege] {
        colleges.filter { college in
            let matchesSearch = searchText.isEmpty || college.name.localizedCaseInsensitiveContains(searchText)
            let matchesFilter = filterProgress == "All" || college.progressStatus == filterProgress
            return matchesSearch && matchesFilter
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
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
                .padding()
                .background(Color.orange.opacity(0.1))
            }
            
            if colleges.isEmpty && !isLoading {
                VStack(spacing: 16) {
                    Image(systemName: "building.columns")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("No Colleges Added Yet")
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text("Keep track of your applications, deadlines, Common App status, and requirement checklists in one place.")
                        .font(.body)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                    Button {
                        showingAddCollege = true
                    } label: {
                        Label("Add Your First College", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List {
                    ForEach(filteredColleges) { college in
                        NavigationLink(destination: CollegeDetailView(
                            college: college,
                            onUpdate: { updated in
                                try await updateCollege(updated)
                            },
                            onDelete: { toDelete in
                                await deleteCollege(toDelete)
                            }
                        )) {
                            CollegeRowView(college: college)
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                Task { await deleteCollege(college) }
                            } label: {
                                Label("Delete College", systemImage: "trash")
                            }
                        }
                    }
                }
                .searchable(text: $searchText, prompt: "Search colleges...")
            }
        }
        .navigationTitle("My Colleges")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAddCollege = true
                } label: {
                    Label("Add College", systemImage: "plus")
                }
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await fetchColleges() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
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
            colleges = try await SupabaseManager.client
                .from("private_colleges")
                .select()
                .order("created_at", ascending: false)
                .execute()
                .value
        } catch {
            print("Error fetching colleges: \(error)")
            errorMessage = "Failed to load colleges: \(error.localizedDescription)"
        }
        isLoading = false
    }
    
    private func resolveUserId() async -> UUID? {
        if let id = AuthViewModel.shared.currentProfile?.id {
            return id
        }
        if let user = try? await SupabaseManager.client.auth.user() {
            return user.id
        }
        return nil
    }
    
    private func addCollege(_ college: PrivateCollege) async throws {
        var collegeToInsert = college
        if collegeToInsert.userId == nil {
            collegeToInsert.userId = await resolveUserId()
        }
        
        let inserted: PrivateCollege = try await SupabaseManager.client
            .from("private_colleges")
            .insert(collegeToInsert)
            .select()
            .single()
            .execute()
            .value
        
        await MainActor.run {
            colleges.insert(inserted, at: 0)
        }
    }
    
    private func updateCollege(_ college: PrivateCollege) async throws {
        guard let id = college.id else { return }
        
        let updated: PrivateCollege = try await SupabaseManager.client
            .from("private_colleges")
            .update(college)
            .eq("id", value: id)
            .select()
            .single()
            .execute()
            .value
        
        await MainActor.run {
            if let index = colleges.firstIndex(where: { $0.id == id }) {
                colleges[index] = updated
            }
        }
    }
    
    private func deleteCollege(_ college: PrivateCollege) async {
        guard let id = college.id else { return }
        do {
            try await SupabaseManager.client
                .from("private_colleges")
                .delete()
                .eq("id", value: id)
                .execute()
            
            await MainActor.run {
                colleges.removeAll { $0.id == id }
            }
        } catch {
            print("Error deleting college: \(error)")
            await MainActor.run {
                errorMessage = "Failed to delete college: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - College Row View

struct CollegeRowView: View {
    let college: PrivateCollege
    
    var reqSummary: (completed: Int, total: Int)? {
        let items = RequirementItem.parse(college.requirements)
        guard !items.isEmpty else { return nil }
        let completed = items.filter { $0.isCompleted }.count
        return (completed, items.count)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text(college.name)
                    .font(.headline)
                    .fontWeight(.semibold)
                
                Spacer()
                
                if let status = college.progressStatus {
                    ProgressBadge(status: status)
                }
            }
            
            HStack(spacing: 12) {
                // Deadline
                if let deadline = college.appDeadline {
                    HStack(spacing: 4) {
                        Image(systemName: "calendar")
                        Text("Deadline: \(deadline, format: .dateTime.month(.abbreviated).day().year())")
                        Text("(\(daysRemaining(until: deadline)))")
                            .foregroundColor(isOverdue(deadline) ? .red : .secondary)
                    }
                    .font(.caption)
                    .foregroundColor(isOverdue(deadline) ? .red : .secondary)
                } else {
                    Text("No deadline set")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                
                // Common App
                if let commonApp = college.commonAppStatus, !commonApp.isEmpty {
                    CommonAppBadge(status: commonApp)
                }
                
                // Requirements summary
                if let summary = reqSummary {
                    HStack(spacing: 3) {
                        Image(systemName: summary.completed == summary.total ? "checkmark.circle.fill" : "checklist")
                            .foregroundColor(summary.completed == summary.total ? .green : .secondary)
                        Text("\(summary.completed)/\(summary.total) reqs")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
    
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < Calendar.current.startOfDay(for: Date())
    }
    
    private func daysRemaining(until deadline: Date) -> String {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfDeadline = calendar.startOfDay(for: deadline)
        let components = calendar.dateComponents([.day], from: startOfToday, to: startOfDeadline)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "\(abs(days))d ago"
        } else if days == 0 {
            return "Today"
        } else if days == 1 {
            return "Tomorrow"
        } else {
            return "\(days)d left"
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
        case "In Progress": return "clock"
        case "Ready to Submit": return "arrow.up.circle"
        case "Submitted": return "checkmark.circle"
        case "Accepted": return "star.fill"
        case "Deferred": return "pause.circle"
        case "Waitlisted": return "list.bullet.clipboard"
        case "Declined": return "xmark.circle"
        case "Withdrawn": return "arrow.uturn.backward"
        default: return "tag"
        }
    }
    
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: iconName)
                .font(.system(size: 8, weight: .bold))
            Text(status)
                .font(.caption2)
                .fontWeight(.semibold)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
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
        HStack(spacing: 3) {
            Image(systemName: isOnCommonApp ? "doc.text.fill" : "doc.text")
            Text(status == "On Common App" ? "Common App" : status)
        }
        .font(.caption2)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(isOnCommonApp ? Color.indigo.opacity(0.15) : Color.secondary.opacity(0.12))
        .foregroundColor(isOnCommonApp ? .indigo : .secondary)
        .clipShape(Capsule())
    }
}

// MARK: - College Detail View

struct CollegeDetailView: View {
    @State var college: PrivateCollege
    var onUpdate: (PrivateCollege) async throws -> Void
    var onDelete: (PrivateCollege) async -> Void
    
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
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header card
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(college.name)
                            .font(.largeTitle)
                            .fontWeight(.bold)
                        
                        HStack(spacing: 8) {
                            if let status = college.progressStatus {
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
                        Label("Edit", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
                
                if let errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundColor(.red)
                    }
                    .padding()
                    .background(Color.red.opacity(0.1))
                    .cornerRadius(8)
                }
                
                // Key Dates Section
                VStack(alignment: .leading, spacing: 10) {
                    Text("Application Timeline")
                        .font(.headline)
                    
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Opens")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if let openDate = college.appOpenDate {
                                HStack(spacing: 4) {
                                    Image(systemName: "calendar.badge.clock")
                                    Text(openDate, format: .dateTime.month(.wide).day().year())
                                }
                                .font(.body)
                            } else {
                                Text("Not specified")
                                    .font(.body)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                        .cornerRadius(8)
                        
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Deadline")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if let deadline = college.appDeadline {
                                HStack(spacing: 4) {
                                    Image(systemName: "calendar")
                                    Text(deadline, format: .dateTime.month(.wide).day().year())
                                }
                                .font(.body)
                                .fontWeight(.medium)
                                
                                Text(countdownText(for: deadline))
                                    .font(.caption)
                                    .foregroundColor(isOverdue(deadline) ? .red : .blue)
                            } else {
                                Text("Not specified")
                                    .font(.body)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                        .cornerRadius(8)
                    }
                }
                .padding()
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
                
                // Status & Quick Change Section
                VStack(alignment: .leading, spacing: 12) {
                    Text("Application Status")
                        .font(.headline)
                    
                    HStack(spacing: 16) {
                        Text("Current Progress:")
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
                        .frame(width: 180)
                        
                        Spacer()
                    }
                    
                    HStack(spacing: 16) {
                        Text("Common App:")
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
                        .frame(width: 220)
                        
                        Spacer()
                    }
                }
                .padding()
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
                
                // Requirements Checklist Section
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Requirements & Checklist")
                            .font(.headline)
                        
                        Spacer()
                        
                        let items = requirementsList
                        if !items.isEmpty {
                            let completed = items.filter { $0.isCompleted }.count
                            Text("\(completed) of \(items.count) completed")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    
                    let items = requirementsList
                    if items.isEmpty {
                        VStack(spacing: 8) {
                            Text("No requirements defined yet.")
                                .font(.callout)
                                .foregroundColor(.secondary)
                            
                            Button("Insert Standard Checklist") {
                                Task { await insertDefaultRequirements() }
                            }
                            .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    } else {
                        VStack(spacing: 6) {
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                HStack {
                                    Button {
                                        Task { await toggleRequirement(at: index) }
                                    } label: {
                                        Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                                            .font(.title3)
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
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                    
                    Divider()
                        .padding(.vertical, 4)
                    
                    // Quick add requirement item
                    HStack {
                        TextField("Add a requirement (e.g. 2 Teacher Recs, Essay)", text: $newRequirementTitle)
                            .textFieldStyle(.roundedBorder)
                        
                        Button("Add") {
                            Task { await addSingleRequirement() }
                        }
                        .disabled(newRequirementTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .padding()
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
                
                // Notes Section
                VStack(alignment: .leading, spacing: 8) {
                    Text("Notes")
                        .font(.headline)
                    
                    if let notes = college.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(notes)
                            .font(.body)
                            .foregroundColor(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("No notes added. Click Edit to add campus notes, interview dates, portal passwords, or contacts.")
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(10)
                
                // Delete button
                HStack {
                    Spacer()
                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("Delete College", systemImage: "trash")
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 10)
            }
            .padding()
        }
        .navigationTitle(college.name)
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
                    await onDelete(college)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently remove \(college.name) from your private colleges list.")
        }
    }
    
    private func updateProgressStatus(_ newStatus: String) async {
        var updated = college
        updated.progressStatus = newStatus
        do {
            try await onUpdate(updated)
            self.college = updated
        } catch {
            errorMessage = "Failed to update status: \(error.localizedDescription)"
        }
    }
    
    private func updateCommonAppStatus(_ newStatus: String) async {
        var updated = college
        updated.commonAppStatus = newStatus
        do {
            try await onUpdate(updated)
            self.college = updated
        } catch {
            errorMessage = "Failed to update Common App status: \(error.localizedDescription)"
        }
    }
    
    private func toggleRequirement(at index: Int) async {
        var items = requirementsList
        guard index < items.count else { return }
        items[index].isCompleted.toggle()
        var updated = college
        updated.requirements = RequirementItem.format(items)
        do {
            try await onUpdate(updated)
            self.college = updated
        } catch {
            errorMessage = "Failed to save checklist: \(error.localizedDescription)"
        }
    }
    
    private func removeRequirement(at index: Int) async {
        var items = requirementsList
        guard index < items.count else { return }
        items.remove(at: index)
        var updated = college
        updated.requirements = items.isEmpty ? nil : RequirementItem.format(items)
        do {
            try await onUpdate(updated)
            self.college = updated
        } catch {
            errorMessage = "Failed to update requirements: \(error.localizedDescription)"
        }
    }
    
    private func addSingleRequirement() async {
        let trimmed = newRequirementTitle.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var items = requirementsList
        items.append(RequirementItem(title: trimmed, isCompleted: false))
        var updated = college
        updated.requirements = RequirementItem.format(items)
        newRequirementTitle = ""
        do {
            try await onUpdate(updated)
            self.college = updated
        } catch {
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
        var updated = college
        updated.requirements = RequirementItem.format(defaults)
        do {
            try await onUpdate(updated)
            self.college = updated
        } catch {
            errorMessage = "Failed to load requirements template: \(error.localizedDescription)"
        }
    }
    
    private func isOverdue(_ date: Date) -> Bool {
        Calendar.current.startOfDay(for: date) < Calendar.current.startOfDay(for: Date())
    }
    
    private func countdownText(for date: Date) -> String {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        let startOfDeadline = calendar.startOfDay(for: date)
        let components = calendar.dateComponents([.day], from: startOfToday, to: startOfDeadline)
        guard let days = components.day else { return "" }
        if days < 0 {
            return "Overdue by \(abs(days)) days"
        } else if days == 0 {
            return "Due today!"
        } else if days == 1 {
            return "Due tomorrow"
        } else {
            return "\(days) days remaining"
        }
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
                    TextField("College Name *", text: $name)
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
                            .frame(minHeight: 80)
                            .font(.system(.body, design: .monospaced))
                        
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
                    TextField("Notes (campus impressions, portal login, contacts...)", text: $notes, axis: .vertical)
                        .lineLimit(3...5)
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
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(8)
                }
            }
        }
        .frame(minWidth: 500, minHeight: 520)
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
                    TextField("College Name *", text: $name)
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
                            .frame(minHeight: 100)
                            .font(.system(.body, design: .monospaced))
                        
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
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(3...6)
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
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(8)
                }
            }
        }
        .frame(minWidth: 500, minHeight: 520)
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
