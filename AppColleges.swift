import SwiftUI
import Supabase

struct MyCollegesView: View {
    @State private var colleges: [PrivateCollege] = []
    @State private var showingAddCollege = false
    
    var body: some View {
        List {
            ForEach(colleges) { college in
                NavigationLink(destination: CollegeDetailView(college: college)) {
                    VStack(alignment: .leading) {
                        Text(college.name).font(.headline)
                        if let status = college.progressStatus {
                            Text(status).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("My Colleges")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingAddCollege = true } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .task { await fetchColleges() }
        .sheet(isPresented: $showingAddCollege) {
            AddCollegeView { newCollege in
                await addCollege(newCollege)
                showingAddCollege = false
            }
        }
    }
    
    private func fetchColleges() async {
        do {
            colleges = try await SupabaseManager.client
                .from("private_colleges")
                .select()
                .execute()
                .value
        } catch {
            print("Error fetching colleges: \(error)")
        }
    }
    
    private func addCollege(_ college: PrivateCollege) async {
        do {
            let inserted: PrivateCollege = try await SupabaseManager.client
                .from("private_colleges")
                .insert(college)
                .select()
                .single()
                .execute()
                .value
            colleges.append(inserted)
        } catch {
            print("Error adding college: \(error)")
        }
    }
}

struct CollegeDetailView: View {
    let college: PrivateCollege
    
    var body: some View {
        Form {
            Section("Details") {
                LabeledContent("Name", value: college.name)
                LabeledContent("App Opens", value: college.appOpenDate ?? "Not set")
                LabeledContent("Deadline", value: college.appDeadline ?? "Not set")
                LabeledContent("Common App", value: college.commonAppStatus ?? "Not set")
            }
            
            Section("Progress") {
                Text(college.progressStatus ?? "No status")
            }
            
            if let reqs = college.requirements {
                Section("Requirements") {
                    Text(reqs)
                }
            }
            
            if let notes = college.notes {
                Section("Notes") {
                    Text(notes)
                }
            }
        }
        .padding()
        .navigationTitle(college.name)
    }
}

struct AddCollegeView: View {
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss
    var onSave: (PrivateCollege) async -> Void
    
    var body: some View {
        NavigationStack {
            Form {
                TextField("College Name", text: $name)
            }
            .padding()
            .navigationTitle("Add College")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let newCollege = PrivateCollege(name: name)
                        Task { await onSave(newCollege) }
                    }
                    .disabled(name.isEmpty)
                }
            }
        }
        .frame(width: 300, height: 150)
    }
}
