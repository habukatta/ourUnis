import Foundation

// Model structs are marked nonisolated to avoid main-actor-isolated Codable
// conformance issues with Supabase's concurrent decoding.

nonisolated struct Profile: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var displayName: String?
    var friendCode: String
    var shareMyColleges: Bool
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case friendCode = "friend_code"
        case shareMyColleges = "share_my_colleges"
        case createdAt = "created_at"
    }
}

nonisolated struct TaskItem: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var userId: UUID?
    var title: String
    var notes: String?
    var dueDate: Date?
    var isCompleted: Bool
    var category: String
    var priority: Int
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case title, notes
        case dueDate = "due_date"
        case isCompleted = "is_completed"
        case category, priority
        case createdAt = "created_at"
    }
}

nonisolated struct PrivateCollege: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var userId: UUID?
    var name: String
    var appOpenDate: String?
    var appDeadline: String?
    var commonAppStatus: String?
    var progressStatus: String?
    var requirements: String?
    var notes: String?
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case name
        case appOpenDate = "app_open_date"
        case appDeadline = "app_deadline"
        case commonAppStatus = "common_app_status"
        case progressStatus = "progress_status"
        case requirements, notes
        case createdAt = "created_at"
    }
}

nonisolated struct Connection: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var user1Id: UUID
    var user2Id: UUID
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case user1Id = "user1_id"
        case user2Id = "user2_id"
        case createdAt = "created_at"
    }
}

nonisolated struct SharedCollege: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var connectionId: UUID
    var name: String
    var addedBy: UUID
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case connectionId = "connection_id"
        case name
        case addedBy = "added_by"
        case createdAt = "created_at"
    }
}

nonisolated struct SharedCollegeProgress: Codable, Hashable, Sendable {
    var sharedCollegeId: UUID
    var userId: UUID
    var appStatus: String?
    
    enum CodingKeys: String, CodingKey {
        case sharedCollegeId = "shared_college_id"
        case userId = "user_id"
        case appStatus = "app_status"
    }
}

nonisolated struct Vote: Codable, Hashable, Sendable {
    var sharedCollegeId: UUID
    var userId: UUID
    var voteValue: Int
    
    enum CodingKeys: String, CodingKey {
        case sharedCollegeId = "shared_college_id"
        case userId = "user_id"
        case voteValue = "vote_value"
    }
}
