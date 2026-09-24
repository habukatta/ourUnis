import SwiftUI
import Supabase

struct AppTasksView: View {
    @State private var tasks: [TaskItem] = []
    @State private var showingAddTask = false
    
    var body: some View {
        List {
            Section("Schoolwork") {
                ForEach(tasks.filter { $0.category == "Schoolwork" }) { task in
                    TaskRow(task: task, onToggle: toggleTask, onDelete: deleteTask)
                }
            }
            
            Section("Personal") {
                ForEach(tasks.filter { $0.category == "Personal" }) { task in
                    TaskRow(task: task, onToggle: toggleTask, onDelete: deleteTask)
                }
            }
        }
        .navigationTitle("Daily Tasks")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingAddTask = true } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .task {
            await fetchTasks()
        }
        .sheet(isPresented: $showingAddTask) {
            AddTaskView { newTask in
                await addTask(newTask)
                showingAddTask = false
            }
        }
    }
    
    private func fetchTasks() async {
        do {
            tasks = try await SupabaseManager.client
                .from("tasks")
                .select()
                .order("created_at", ascending: false)
                .execute()
                .value
        } catch {
            print("Error fetching tasks: \(error)")
        }
    }
    
    private func addTask(_ task: TaskItem) async {
        do {
            let insertedTask: TaskItem = try await SupabaseManager.client
                .from("tasks")
                .insert(task)
                .select()
                .single()
                .execute()
                .value
            tasks.insert(insertedTask, at: 0)
        } catch {
            print("Error adding task: \(error)")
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
            
            if let index = tasks.firstIndex(where: { $0.id == id }) {
                tasks[index] = updatedTask
            }
        } catch {
            print("Error toggling task: \(error)")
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
            
            tasks.removeAll { $0.id == id }
        } catch {
            print("Error deleting task: \(error)")
        }
    }
}

struct TaskRow: View {
    let task: TaskItem
    let onToggle: (TaskItem) async -> Void
    let onDelete: (TaskItem) async -> Void
    
    var body: some View {
        HStack {
            Button {
                Task { await onToggle(task) }
            } label: {
                Image(systemName: task.isCompleted ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(task.isCompleted ? .green : .secondary)
            }
            .buttonStyle(.plain)
            
            VStack(alignment: .leading) {
                Text(task.title)
                    .strikethrough(task.isCompleted)
                if let notes = task.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            
            Button {
                Task { await onDelete(task) }
            } label: {
                Image(systemName: "trash")
                    .foregroundColor(.red)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }
}

struct AddTaskView: View {
    @State private var title = ""
    @State private var notes = ""
    @State private var category = "Schoolwork"
    @Environment(\.dismiss) private var dismiss
    
    let categories = ["Schoolwork", "Personal"]
    var onSave: (TaskItem) async -> Void
    
    var body: some View {
        NavigationStack {
            Form {
                TextField("Task Title", text: $title)
                TextField("Notes (optional)", text: $notes)
                Picker("Category", selection: $category) {
                    ForEach(categories, id: \.self) {
                        Text($0).tag($0)
                    }
                }
            }
            .padding()
            .navigationTitle("New Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let newTask = TaskItem(title: title, notes: notes.isEmpty ? nil : notes, isCompleted: false, category: category, priority: 0)
                        Task { await onSave(newTask) }
                    }
                    .disabled(title.isEmpty)
                }
            }
        }
        .frame(width: 400, height: 300)
    }
}
