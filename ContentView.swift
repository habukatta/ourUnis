import SwiftUI
import Supabase

struct ContentView: View {
    var authVM = AuthViewModel.shared
    
    var body: some View {
        Group {
            if authVM.isAuthenticated {
                MainNavigationView()
            } else {
                AuthView()
            }
        }
        .task {
            await authVM.checkSession()
        }
    }
}

struct MainNavigationView: View {
    var body: some View {
        NavigationSplitView {
            List {
                Section("Planner") {
                    NavigationLink(destination: AppTasksView()) {
                        Label("Daily Tasks", systemImage: "checklist")
                    }
                }
                
                Section("Colleges") {
                    NavigationLink(destination: MyCollegesView()) {
                        Label("My Colleges", systemImage: "building.columns")
                    }
                    NavigationLink(destination: ConnectionsView()) {
                        Label("Shared Colleges", systemImage: "person.2")
                    }
                }
                
                Section("Settings") {
                    NavigationLink(destination: ProfileView()) {
                        Label("Profile", systemImage: "person.crop.circle")
                    }
                }
            }
            .navigationTitle("Luh App")
        } detail: {
            Text("Select an item from the sidebar")
                .foregroundColor(.secondary)
        }
    }
}

struct ProfileView: View {
    var authVM = AuthViewModel.shared
    
    var body: some View {
        Form {
            if let profile = authVM.currentProfile {
                Section("My Info") {
                    LabeledContent("Friend Code", value: profile.friendCode)
                    
                    // Toggle for sharing colleges
                    // Needs an update function in a real app, keeping simple for V1 read-only view
                    Text("Sharing My Colleges: \(profile.shareMyColleges ? "Yes" : "No")")
                }
            }
            
            Section {
                Button("Sign Out", role: .destructive) {
                    Task {
                        await authVM.signOut()
                    }
                }
            }
        }
        .padding()
        .navigationTitle("Profile")
    }
}

#Preview {
    ContentView()
}
