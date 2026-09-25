import SwiftUI
import Supabase

struct AppTasksView: View {
    @State private var tasks: [TaskItem] = []
    @State private var showingAddTask = false
    @State private var editingTask: TaskItem? = nil
    @State private var isLoading = false
    @State private var errorMessage: String? = nil
    
    var body: some View {
        List {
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
                            onToggle: toggleTask,
                            onEdit: { taskToEdit in editingTask = taskToEdit },
                            onDelete: deleteTask
                        )
                    }
                }
            }
        }
        .navigationTitle("Daily Tasks")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAddTask = true
                } label: {
                    Label("Add Task", systemImage: "plus")
                }
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await fetchTasks() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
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
        if let id = AuthViewModel.shared.currentProfile?.id {
            return id
        }
        if let user = try? await SupabaseManager.client.auth.user() {
            return user.id
        }
        return nil
    }
    
    private func addTask(_ task: TaskItem) async throws {
        var taskToInsert = task
        if taskToInsert.userId == nil {
            taskToInsert.userId = await resolveUserId()
        }
        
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
        guard let id = task.id else { return }
        
        let updatedTask: TaskItem = try await SupabaseManager.client
            .from("tasks")
            .update(task)
            .eq("id", value: id)
            .select()
            .single()
            .execute()
            .value
        
        await MainActor.run {
            if let index = tasks.firstIndex(where: { $0.id == id }) {
                tasks[index] = updatedTask
            }
        }
    }
    
    private func toggleTask(_ task: TaskItem) async {
        guard let id = task.id else { return }
        do {
            let updatedTask: TaskItem = try await SupabaseManager.client
                .from("tasks")
                .update(["is_completed": !task.isCompleted])
                .eq("id", value: id)
                .select()
                .single()
                .execute()
                .value
            
            await MainActor.run {
                if let index = tasks.firstIndex(where: { $0.id == id }) {
                    tasks[index] = updatedTask
                }
            }
        } catch {
            print("Error toggling task: \(error)")
            await MainActor.run {
                errorMessage = "Failed to toggle task: \(error.localizedDescription)"
            }
        }
    }
    
    private func deleteTask(_ task: TaskItem) async {
        guard let id = task.id else { return }
        do {
            try await SupabaseManager.client
                .from("tasks")
                .delete()
                .eq("id", value: id)
                .execute()
            
            await MainActor.run {
                tasks.removeAll { $0.id == id }
            }
        } catch {
            print("Error deleting task: \(error)")
            await MainActor.run {
                errorMessage = "Failed to delete task: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Priority Presentation Helpers

extension TaskPriority {
    var color: Color {
        switch self {
        case .low: return .blue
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
        return Calendar.current.startOfDay(for: date) < Calendar.current.startOfDay(for: Date())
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
