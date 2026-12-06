import SwiftUI
import Supabase

struct AppTasksView: View {
    @State private var tasks: [TaskItem] = []
    @State private var showingAddTask = false
    @State private var editingTask: TaskItem? = nil
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    
    var body: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: "Daily Tasks") {
                HStack(spacing: 8) {
                    Button {
                        Task { await fetchTasks() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isLoading)
                    
                    Button {
                        showingAddTask = true
                    } label: {
                        Label("Add Task", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            
            List {
                let todayStart = Calendar.current.startOfDay(for: Date())
                
                if let errorMessage = errorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(errorMessage)
                                .font(.callout)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                
                Section("Schoolwork") {
                    let schoolworkTasks = tasks.filter { $0.category == "Schoolwork" }
                    if schoolworkTasks.isEmpty {
                        Text("No schoolwork tasks yet.")
                            .foregroundColor(.secondary)
                            .font(.callout)
                    } else {
                        ForEach(schoolworkTasks) { task in
                            TaskRow(
                                task: task,
                                todayStart: todayStart,
                                onToggle: toggleTask,
                                onEdit: { taskToEdit in editingTask = taskToEdit },
                                onDelete: deleteTask
                            )
                        }
                    }
                }
                
                Section("Personal") {
                    let personalTasks = tasks.filter { $0.category == "Personal" }
                    if personalTasks.isEmpty {
                        Text("No personal tasks yet.")
                            .foregroundColor(.secondary)
                            .font(.callout)
                    } else {
                        ForEach(personalTasks) { task in
                            TaskRow(
                                task: task,
                                todayStart: todayStart,
                                onToggle: toggleTask,
                                onEdit: { taskToEdit in editingTask = taskToEdit },
                                onDelete: deleteTask
                            )
                        }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
        }
        .background(Color(NSColor.windowBackgroundColor))
        .navigationTitle("Daily Tasks")
        .task {
            await fetchTasks()
        }
        .sheet(isPresented: $showingAddTask) {
            AddTaskView { newTask in
                try await addTask(newTask)
            }
        }
        .sheet(item: $editingTask) { task in
            EditTaskView(task: task) { updated in
                try await updateTask(updated)
            }
        }
    }
    
    private func fetchTasks() async {
        isLoading = true
        errorMessage = nil
        do {
            tasks = try await SupabaseManager.client
                .from("tasks")
                .select()
                .order("created_at", ascending: false)
                .execute()
                .value
        } catch {
            print("Error fetching tasks: \(error)")
            errorMessage = "Failed to load tasks: \(error.localizedDescription)"
        }
        isLoading = false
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
    
    private func addTask(_ task: TaskItem) async throws {
        guard let uid = await resolveUserId() else {
            throw NSError(
                domain: "AppTasks",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Unable to verify your signed-in account."]
            )
        }
        var taskToInsert = task
        taskToInsert.userId = uid
        
        let insertedTask: TaskItem = try await SupabaseManager.client
            .from("tasks")
            .insert(taskToInsert)
            .select()
            .single()
            .execute()
            .value
        
        await MainActor.run {
            tasks.insert(insertedTask, at: 0)
        }
    }
    
    private func updateTask(_ task: TaskItem) async throws {
        guard let id = task.id else {
            throw NSError(
                domain: "AppTasks",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Task ID is missing."]
            )
        }
        guard let uid = await resolveUserId() else {
            throw NSError(
                domain: "AppTasks",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Unable to verify your signed-in account."]
            )
        }
        
        let previousIndex = tasks.firstIndex(where: { $0.id == id })
        let previousTask = previousIndex.map { tasks[$0] }
        
        // Optimistic UI update
        await MainActor.run {
            errorMessage = nil
            if let index = previousIndex {
                tasks[index] = task
            }
        }
        
        let payload = TaskMutableUpdate(from: task)
        
        do {
            let updatedRows: [TaskItem] = try await SupabaseManager.client
                .from("tasks")
                .update(payload)
                .eq("id", value: id)
                .eq("user_id", value: uid)
                .select()
                .execute()
                .value
            
            guard let updatedTask = updatedRows.first else {
                throw NSError(
                    domain: "AppTasks",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "Task could not be updated (not found or permission denied)."]
                )
            }
            
            await MainActor.run {
                if let index = tasks.firstIndex(where: { $0.id == id }) {
                    tasks[index] = updatedTask
                }
            }
        } catch {
            // Rollback optimistic update on failure or 0 affected rows
            await MainActor.run {
                if let index = tasks.firstIndex(where: { $0.id == id }), let previousTask {
                    tasks[index] = previousTask
                }
                errorMessage = "Failed to update task: \(error.localizedDescription)"
            }
            throw error
        }
    }
    
    private func toggleTask(_ task: TaskItem) async {
        guard let id = task.id else { return }
        guard let uid = await resolveUserId() else {
            await MainActor.run {
                errorMessage = "Unable to verify your signed-in account."
            }
            return
        }
        
        let previousCompleted = task.isCompleted
        let targetCompleted = !previousCompleted
        
        // Optimistic UI toggle
        await MainActor.run {
            errorMessage = nil
            if let index = tasks.firstIndex(where: { $0.id == id }) {
                tasks[index].isCompleted = targetCompleted
            }
        }
        
        do {
            let updatedRows: [TaskItem] = try await SupabaseManager.client
                .from("tasks")
                .update(["is_completed": targetCompleted])
                .eq("id", value: id)
                .eq("user_id", value: uid)
                .select()
                .execute()
                .value
            
            guard let updatedTask = updatedRows.first else {
                throw NSError(
                    domain: "AppTasks",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "Task could not be updated (not found or permission denied)."]
                )
            }
            
            await MainActor.run {
                if let index = tasks.firstIndex(where: { $0.id == id }) {
                    tasks[index] = updatedTask
                }
            }
        } catch {
            print("Error toggling task: \(error)")
            // Rollback optimistic toggle on failure or 0 affected rows
            await MainActor.run {
                if let index = tasks.firstIndex(where: { $0.id == id }) {
                    tasks[index].isCompleted = previousCompleted
                }
                errorMessage = "Failed to toggle task: \(error.localizedDescription)"
            }
        }
    }
    
    private func deleteTask(_ task: TaskItem) async {
        guard let id = task.id else { return }
        guard let uid = await resolveUserId() else {
            await MainActor.run {
                errorMessage = "Unable to verify your signed-in account."
            }
            return
        }
        
        let snapshot: (index: Int, item: TaskItem)? = await MainActor.run {
            errorMessage = nil
            guard let index = tasks.firstIndex(where: { $0.id == id }) else { return nil }
            let existing = tasks[index]
            tasks.remove(at: index)
            return (index, existing)
        }
        
        do {
            let deletedRows: [TaskItem] = try await SupabaseManager.client
                .from("tasks")
                .delete()
                .eq("id", value: id)
                .eq("user_id", value: uid)
                .select()
                .execute()
                .value
            
            guard !deletedRows.isEmpty else {
                throw NSError(
                    domain: "AppTasks",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "Task could not be deleted (not found or permission denied)."]
                )
            }
        } catch {
            print("Error deleting task: \(error)")
            // Rollback optimistic removal on failure or 0 affected rows
            await MainActor.run {
                if let snapshot, !tasks.contains(where: { $0.id == id }) {
                    tasks.insert(snapshot.item, at: min(snapshot.index, tasks.count))
                }
                errorMessage = "Failed to delete task: \(error.localizedDescription)"
            }
        }
    }
}

private nonisolated final class CachedTaskISOFormatter: @unchecked Sendable {
    private let formatter: ISO8601DateFormatter
    private let lock = NSLock()
    
    init() {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime]
        self.formatter = df
    }
    
    func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

private nonisolated struct TaskMutableUpdate: Encodable, Sendable {
    private static let isoFormatter = CachedTaskISOFormatter()
    
    let title: String
    let notes: String?
    let dueDate: Date?
    let isCompleted: Bool
    let category: String
    let priority: Int
    
    enum CodingKeys: String, CodingKey {
        case title
        case notes
        case dueDate = "due_date"
        case isCompleted = "is_completed"
        case category
        case priority
    }
    
    init(from task: TaskItem) {
        self.title = task.title
        self.notes = task.notes
        self.dueDate = task.dueDate
        self.isCompleted = task.isCompleted
        self.category = task.category
        self.priority = task.priority
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        if let notes {
            try container.encode(notes, forKey: .notes)
        } else {
            try container.encodeNil(forKey: .notes)
        }
        if let dueDate {
            try container.encode(Self.isoFormatter.string(from: dueDate), forKey: .dueDate)
        } else {
            try container.encodeNil(forKey: .dueDate)
        }
        try container.encode(isCompleted, forKey: .isCompleted)
        try container.encode(category, forKey: .category)
        try container.encode(priority, forKey: .priority)
    }
}

// MARK: - Priority Presentation Helpers

extension TaskPriority {
    var color: Color {
        switch self {
        case .low: return .green
        case .medium: return .orange
        case .high: return .red
        }
    }
    
    var iconName: String {
        switch self {
        case .low: return "arrow.down"
        case .medium: return "minus"
        case .high: return "exclamationmark"
        }
    }
}

struct PriorityBadge: View {
    let priority: TaskPriority
    
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: priority.iconName)
                .font(.system(size: 8, weight: .bold))
            Text(priority.title)
                .font(.caption2)
                .fontWeight(.semibold)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(priority.color.opacity(0.15))
        .foregroundColor(priority.color)
        .clipShape(Capsule())
    }
}

// MARK: - Task Row

struct TaskRow: View {
    let task: TaskItem
    var todayStart: Date = Calendar.current.startOfDay(for: Date())
    let onToggle: (TaskItem) async -> Void
    let onEdit: (TaskItem) -> Void
    let onDelete: (TaskItem) async -> Void
    
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                Task { await onToggle(task) }
            } label: {
                Image(systemName: task.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(task.isCompleted ? .green : .secondary)
            }
            .buttonStyle(.plain)
            
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(task.title)
                        .font(.body)
                        .fontWeight(.medium)
                        .strikethrough(task.isCompleted)
                        .foregroundColor(task.isCompleted ? .secondary : .primary)
                    
                    PriorityBadge(priority: task.taskPriority)
                }
                
                HStack(spacing: 12) {
                    if let dueDate = task.dueDate {
                        HStack(spacing: 4) {
                            Image(systemName: "calendar")
                            Text(dueDate, format: .dateTime.month(.abbreviated).day().year())
                        }
                        .font(.caption)
                        .foregroundColor(isOverdue(dueDate, isCompleted: task.isCompleted) ? .red : .secondary)
                    }
                    
                    if let notes = task.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            
            Spacer()
            
            HStack(spacing: 8) {
                Button {
                    onEdit(task)
                } label: {
                    Image(systemName: "pencil")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Edit Task")
                
                Button {
                    Task { await onDelete(task) }
                } label: {
                    Image(systemName: "trash")
                        .foregroundColor(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
                .help("Delete Task")
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Edit Task...") {
                onEdit(task)
            }
            Button(task.isCompleted ? "Mark Incomplete" : "Mark Complete") {
                Task { await onToggle(task) }
            }
            Divider()
            Button(role: .destructive) {
                Task { await onDelete(task) }
            } label: {
                Text("Delete")
            }
        }
    }
    
    private func isOverdue(_ date: Date, isCompleted: Bool) -> Bool {
        guard !isCompleted else { return false }
        return Calendar.current.startOfDay(for: date) < todayStart
    }
}

// MARK: - Add Task View

struct AddTaskView: View {
    @State private var title = ""
    @State private var notes = ""
    @State private var category = "Schoolwork"
    @State private var priority: TaskPriority = .low
    @State private var hasDueDate = false
    @State private var dueDate = Date()
    @State private var isSaving = false
    @State private var errorMessage: String? = nil
    
    @Environment(\.dismiss) private var dismiss
    
    let categories = ["Schoolwork", "Personal"]
    var onSave: (TaskItem) async throws -> Void
    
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
                
                Section("Task Details") {
                    TextField("Title", text: $title)
                    TextField("Notes (optional)", text: $notes)
                }
                
                Section("Categorization & Priority") {
                    Picker("Category", selection: $category) {
                        ForEach(categories, id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    
                    Picker("Priority", selection: $priority) {
                        ForEach(TaskPriority.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                }
                
                Section("Schedule") {
                    Toggle("Set Due Date", isOn: $hasDueDate)
                    if hasDueDate {
                        DatePicker("Due Date", selection: $dueDate, displayedComponents: [.date])
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            await handleSave()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Saving task...")
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(8)
                }
            }
        }
        .frame(minWidth: 440, minHeight: 380)
    }
    
    private func handleSave() async {
        isSaving = true
        errorMessage = nil
        
        let newTask = TaskItem(
            title: title.trimmingCharacters(in: .whitespaces),
            notes: notes.trimmingCharacters(in: .whitespaces).isEmpty ? nil : notes.trimmingCharacters(in: .whitespaces),
            dueDate: hasDueDate ? dueDate : nil,
            isCompleted: false,
            category: category,
            priority: priority.rawValue
        )
        
        do {
            try await onSave(newTask)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isSaving = false
        }
    }
}

// MARK: - Edit Task View

struct EditTaskView: View {
    let task: TaskItem
    
    @State private var title: String
    @State private var notes: String
    @State private var category: String
    @State private var priority: TaskPriority
    @State private var hasDueDate: Bool
    @State private var dueDate: Date
    @State private var isSaving = false
    @State private var errorMessage: String? = nil
    
    @Environment(\.dismiss) private var dismiss
    
    let categories = ["Schoolwork", "Personal"]
    var onSave: (TaskItem) async throws -> Void
    
    init(task: TaskItem, onSave: @escaping (TaskItem) async throws -> Void) {
        self.task = task
        self.onSave = onSave
        _title = State(initialValue: task.title)
        _notes = State(initialValue: task.notes ?? "")
        _category = State(initialValue: task.category)
        _priority = State(initialValue: task.taskPriority)
        _hasDueDate = State(initialValue: task.dueDate != nil)
        _dueDate = State(initialValue: task.dueDate ?? Date())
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
                
                Section("Task Details") {
                    TextField("Title", text: $title)
                    TextField("Notes (optional)", text: $notes)
                }
                
                Section("Categorization & Priority") {
                    Picker("Category", selection: $category) {
                        ForEach(categories, id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    
                    Picker("Priority", selection: $priority) {
                        ForEach(TaskPriority.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                }
                
                Section("Schedule") {
                    Toggle("Set Due Date", isOn: $hasDueDate)
                    if hasDueDate {
                        DatePicker("Due Date", selection: $dueDate, displayedComponents: [.date])
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            await handleSave()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Updating task...")
                        .padding()
                        .background(.ultraThinMaterial)
                        .cornerRadius(8)
                }
            }
        }
        .frame(minWidth: 440, minHeight: 380)
    }
    
    private func handleSave() async {
        isSaving = true
        errorMessage = nil
        
        var updatedTask = task
        updatedTask.title = title.trimmingCharacters(in: .whitespaces)
        updatedTask.notes = notes.trimmingCharacters(in: .whitespaces).isEmpty ? nil : notes.trimmingCharacters(in: .whitespaces)
        updatedTask.category = category
        updatedTask.priority = priority.rawValue
        updatedTask.dueDate = hasDueDate ? dueDate : nil
        
        do {
            try await onSave(updatedTask)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isSaving = false
        }
    }
}
