import SwiftUI
import Supabase

struct ConnectionsView: View {
    @State private var connections: [Connection] = []
    @State private var friendCode = ""
    @State private var errorMessage: String?
    
    var body: some View {
        List {
            Section("Add a Friend") {
                HStack {
                    TextField("Friend Code", text: $friendCode)
                    Button("Connect") {
                        Task { await addConnection() }
                    }
                    .disabled(friendCode.isEmpty)
                }
                if let errorMessage {
                    Text(errorMessage).foregroundColor(.red).font(.caption)
                }
            }
            
            Section("My Connections") {
                ForEach(connections) { conn in
                    NavigationLink(destination: SharedCollegesView(connection: conn)) {
                        Text("Connection \(conn.id?.uuidString.prefix(8) ?? "")")
                    }
                }
            }
        }
        .navigationTitle("Shared Colleges")
        .task { await fetchConnections() }
    }
    
    private func fetchConnections() async {
        do {
            connections = try await SupabaseManager.client
                .from("connections")
                .select()
                .execute()
                .value
        } catch {
            print("Error fetching connections: \(error)")
        }
    }
    
    private func addConnection() async {
        errorMessage = nil
        do {
            // Find user by friend code
            let friendProfiles: [Profile] = try await SupabaseManager.client
                .from("profiles")
                .select()
                .eq("friend_code", value: friendCode)
                .execute()
                .value
            
            guard let friend = friendProfiles.first else {
                errorMessage = "Friend not found."
                return
            }
            
            let myId = AuthViewModel.shared.currentProfile?.id
            guard let myId = myId, myId != friend.id else {
                errorMessage = "Invalid friend code."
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
            
            connections.append(inserted)
            friendCode = ""
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct SharedCollegesView: View {
    let connection: Connection
    @State private var sharedColleges: [SharedCollege] = []
    @State private var newCollegeName = ""
    
    var body: some View {
        List {
            Section("Add Shared College") {
                HStack {
                    TextField("College Name", text: $newCollegeName)
                    Button("Add") {
                        Task { await addSharedCollege() }
                    }
                    .disabled(newCollegeName.isEmpty)
                }
            }
            
            Section("Colleges") {
                ForEach(sharedColleges) { sc in
                    VStack(alignment: .leading) {
                        Text(sc.name).font(.headline)
                    }
                }
            }
        }
        .navigationTitle("Shared List")
        .task { await fetchSharedColleges() }
    }
    
    private func fetchSharedColleges() async {
        guard let cid = connection.id else { return }
        do {
            sharedColleges = try await SupabaseManager.client
                .from("shared_colleges")
                .select()
                .eq("connection_id", value: cid)
                .execute()
                .value
        } catch {
            print("Error fetching shared colleges: \(error)")
        }
    }
    
    private func addSharedCollege() async {
        guard let cid = connection.id, let uid = AuthViewModel.shared.currentProfile?.id else { return }
        do {
            let sc = SharedCollege(connectionId: cid, name: newCollegeName, addedBy: uid)
            let inserted: SharedCollege = try await SupabaseManager.client
                .from("shared_colleges")
                .insert(sc)
                .select()
                .single()
                .execute()
                .value
            sharedColleges.append(inserted)
            newCollegeName = ""
        } catch {
            print("Error adding shared college: \(error)")
        }
    }
}
