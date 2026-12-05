import Foundation

// Model structs are marked nonisolated to avoid main-actor-isolated Codable
// conformance issues with Supabase's concurrent decoding.

nonisolated struct Profile: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var username: String?
    var displayName: String?
    var friendCode: String
    var shareMyColleges: Bool
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case username
        case displayName = "display_name"
        case friendCode = "friend_code"
        case shareMyColleges = "share_my_colleges"
        case createdAt = "created_at"
    }
}

/// Scoped, read-only profile fields returned by the `get_peer_profiles` RPC.
/// Never includes `friend_code` or email addresses.
nonisolated struct PeerProfile: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let username: String?
    let displayName: String?
    let shareMyColleges: Bool
    let isConnected: Bool
    
    enum CodingKeys: String, CodingKey {
        case id
        case username
        case displayName = "display_name"
        case shareMyColleges = "share_my_colleges"
        case isConnected = "is_connected"
    }
    
    var preferredName: String {
        if let user = username, !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return user
        }
        if let name = displayName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.contains("@") {
            return name
        }
        return "ourUnis Member"
    }
}

/// Lightweight, read-only representation of a connected peer's profile.
nonisolated struct ConnectedProfile: Identifiable, Hashable, Sendable {
    let id: UUID
    let username: String?
    let displayName: String?
    let shareMyColleges: Bool
    let isConnected: Bool
    
    init(from profile: Profile) {
        self.id = profile.id
        self.username = profile.username
        self.displayName = profile.displayName
        self.shareMyColleges = profile.shareMyColleges
        self.isConnected = false
    }
    
    init(from peer: PeerProfile) {
        self.id = peer.id
        self.username = peer.username
        self.displayName = peer.displayName
        self.shareMyColleges = peer.shareMyColleges
        self.isConnected = peer.isConnected
    }
    
    init(
        id: UUID,
        username: String?,
        displayName: String?,
        shareMyColleges: Bool,
        isConnected: Bool = true
    ) {
        self.id = id
        self.username = username
        self.displayName = displayName
        self.shareMyColleges = shareMyColleges
        self.isConnected = isConnected
    }
    
    var preferredName: String {
        if let user = username, !user.trimmingCharacters(in: .whitespaces).isEmpty {
            return user
        }
        if let name = displayName, !name.trimmingCharacters(in: .whitespaces).isEmpty, !name.contains("@") {
            return name
        }
        return "Connected Friend"
    }
}

nonisolated public enum TaskPriority: Int, Codable, CaseIterable, Identifiable, Sendable, Comparable {
    case low = 0
    case medium = 1
    case high = 2
    
    public var id: Int { rawValue }
    
    public var title: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }
    
    public static func < (lhs: TaskPriority, rhs: TaskPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
    
    public static func from(value: Int?) -> TaskPriority {
        guard let value = value else { return .low }
        switch value {
        case 2...: return .high
        case 1: return .medium
        default: return .low
        }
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
    
    var taskPriority: TaskPriority {
        get { TaskPriority.from(value: priority) }
        set { priority = newValue.rawValue }
    }
    
    init(
        id: UUID? = nil,
        userId: UUID? = nil,
        title: String,
        notes: String? = nil,
        dueDate: Date? = nil,
        isCompleted: Bool = false,
        category: String = "Schoolwork",
        priority: Int = 0,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.userId = userId
        self.title = title
        self.notes = notes
        self.dueDate = dueDate
        self.isCompleted = isCompleted
        self.category = category
        self.priority = priority
        self.createdAt = createdAt
    }
    
    enum CodingKeys: String, CodingKey {
        case id
        case userId = "user_id"
        case title, notes
        case dueDate = "due_date"
        case isCompleted = "is_completed"
        case category, priority
        case createdAt = "created_at"
    }
    
    private static let iso8601WithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    
    private static let iso8601Standard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    
    private static let dateOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    
    private static func parseDate(from string: String) -> Date? {
        if let date = iso8601WithFractional.date(from: string) { return date }
        if let date = iso8601Standard.date(from: string) { return date }
        if let date = dateOnlyFormatter.date(from: string) { return date }
        return nil
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id)
        self.userId = try container.decodeIfPresent(UUID.self, forKey: .userId)
        self.title = try container.decode(String.self, forKey: .title)
        self.notes = try container.decodeIfPresent(String.self, forKey: .notes)
        self.isCompleted = try container.decodeIfPresent(Bool.self, forKey: .isCompleted) ?? false
        self.category = try container.decodeIfPresent(String.self, forKey: .category) ?? "Schoolwork"
        self.priority = try container.decodeIfPresent(Int.self, forKey: .priority) ?? 0
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .dueDate) {
            self.dueDate = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .dueDate) {
            self.dueDate = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .dueDate) {
            self.dueDate = Date(timeIntervalSince1970: timestamp)
        } else {
            self.dueDate = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .createdAt) {
            self.createdAt = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .createdAt) {
            self.createdAt = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .createdAt) {
            self.createdAt = Date(timeIntervalSince1970: timestamp)
        } else {
            self.createdAt = nil
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encodeIfPresent(userId, forKey: .userId)
        try container.encode(title, forKey: .title)
        
        if let notes = notes {
            try container.encode(notes, forKey: .notes)
        } else {
            try container.encodeNil(forKey: .notes)
        }
        
        if let dueDate = dueDate {
            let str = Self.iso8601Standard.string(from: dueDate)
            try container.encode(str, forKey: .dueDate)
        } else {
            try container.encodeNil(forKey: .dueDate)
        }
        
        try container.encode(isCompleted, forKey: .isCompleted)
        try container.encode(category, forKey: .category)
        try container.encode(priority, forKey: .priority)
        
        if let createdAt = createdAt {
            let str = Self.iso8601Standard.string(from: createdAt)
            try container.encode(str, forKey: .createdAt)
        }
    }
}

nonisolated public enum CollegeProgressStatus: String, CaseIterable, Identifiable, Sendable {
    case notStarted = "Not Started"
    case inProgress = "In Progress"
    case readyToSubmit = "Ready to Submit"
    case submitted = "Submitted"
    case accepted = "Accepted"
    case deferred = "Deferred"
    case waitlisted = "Waitlisted"
    case declined = "Declined"
    case withdrawn = "Withdrawn"
    
    public var id: String { rawValue }
}

nonisolated public enum CommonAppOption: String, CaseIterable, Identifiable, Sendable {
    case onCommonApp = "On Common App"
    case notOnCommonApp = "Not on Common App"
    case inProgress = "In Progress on Common App"
    case submitted = "Submitted via Common App"
    
    public var id: String { rawValue }
}

nonisolated public struct RequirementItem: Identifiable, Hashable, Sendable {
    public var id = UUID()
    public var title: String
    public var isCompleted: Bool
    
    public init(id: UUID = UUID(), title: String, isCompleted: Bool) {
        self.id = id
        self.title = title
        self.isCompleted = isCompleted
    }
    
    public static func parse(_ raw: String?) -> [RequirementItem] {
        guard let raw = raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        let lines = raw.components(separatedBy: .newlines)
        var items: [RequirementItem] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("[x] ") || trimmed.hasPrefix("[X] ") {
                items.append(RequirementItem(title: String(trimmed.dropFirst(4)), isCompleted: true))
            } else if trimmed.hasPrefix("[ ] ") {
                items.append(RequirementItem(title: String(trimmed.dropFirst(4)), isCompleted: false))
            } else {
                items.append(RequirementItem(title: trimmed, isCompleted: false))
            }
        }
        return items
    }
    
    public static func format(_ items: [RequirementItem]) -> String {
        items.map { item in
            "[\(item.isCompleted ? "x" : " ")] \(item.title)"
        }.joined(separator: "\n")
    }
}

nonisolated struct PrivateCollege: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var userId: UUID?
    var name: String
    var appOpenDate: Date?
    var appDeadline: Date?
    var commonAppStatus: String?
    var progressStatus: String?
    var requirements: String?
    var notes: String?
    var createdAt: Date?
    
    init(
        id: UUID = UUID(),
        userId: UUID? = nil,
        name: String,
        appOpenDate: Date? = nil,
        appDeadline: Date? = nil,
        commonAppStatus: String? = "On Common App",
        progressStatus: String? = "Not Started",
        requirements: String? = nil,
        notes: String? = nil,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.userId = userId
        self.name = name
        self.appOpenDate = appOpenDate
        self.appDeadline = appDeadline
        self.commonAppStatus = commonAppStatus
        self.progressStatus = progressStatus
        self.requirements = requirements
        self.notes = notes
        self.createdAt = createdAt
    }
    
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
    
    private static let iso8601WithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    
    private static let iso8601Standard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    
    private static let dateOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    
    private static func parseDate(from string: String) -> Date? {
        if let date = dateOnlyFormatter.date(from: string) { return date }
        if let date = iso8601WithFractional.date(from: string) { return date }
        if let date = iso8601Standard.date(from: string) { return date }
        return nil
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.userId = try container.decodeIfPresent(UUID.self, forKey: .userId)
        self.name = try container.decode(String.self, forKey: .name)
        self.commonAppStatus = try container.decodeIfPresent(String.self, forKey: .commonAppStatus)
        self.progressStatus = try container.decodeIfPresent(String.self, forKey: .progressStatus)
        self.requirements = try container.decodeIfPresent(String.self, forKey: .requirements)
        self.notes = try container.decodeIfPresent(String.self, forKey: .notes)
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .appOpenDate) {
            self.appOpenDate = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .appOpenDate) {
            self.appOpenDate = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .appOpenDate) {
            self.appOpenDate = Date(timeIntervalSince1970: timestamp)
        } else {
            self.appOpenDate = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .appDeadline) {
            self.appDeadline = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .appDeadline) {
            self.appDeadline = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .appDeadline) {
            self.appDeadline = Date(timeIntervalSince1970: timestamp)
        } else {
            self.appDeadline = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .createdAt) {
            self.createdAt = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .createdAt) {
            self.createdAt = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .createdAt) {
            self.createdAt = Date(timeIntervalSince1970: timestamp)
        } else {
            self.createdAt = nil
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(userId, forKey: .userId)
        try container.encode(name, forKey: .name)
        
        if let appOpenDate = appOpenDate {
            let str = Self.dateOnlyFormatter.string(from: appOpenDate)
            try container.encode(str, forKey: .appOpenDate)
        } else {
            try container.encodeNil(forKey: .appOpenDate)
        }
        
        if let appDeadline = appDeadline {
            let str = Self.dateOnlyFormatter.string(from: appDeadline)
            try container.encode(str, forKey: .appDeadline)
        } else {
            try container.encodeNil(forKey: .appDeadline)
        }
        
        if let commonAppStatus = commonAppStatus {
            try container.encode(commonAppStatus, forKey: .commonAppStatus)
        } else {
            try container.encodeNil(forKey: .commonAppStatus)
        }
        
        if let progressStatus = progressStatus {
            try container.encode(progressStatus, forKey: .progressStatus)
        } else {
            try container.encodeNil(forKey: .progressStatus)
        }
        
        if let requirements = requirements {
            try container.encode(requirements, forKey: .requirements)
        } else {
            try container.encodeNil(forKey: .requirements)
        }
        
        if let notes = notes {
            try container.encode(notes, forKey: .notes)
        } else {
            try container.encodeNil(forKey: .notes)
        }
        
        if let createdAt = createdAt {
            let str = Self.iso8601Standard.string(from: createdAt)
            try container.encode(str, forKey: .createdAt)
        }
    }
}

/// Safe, read-only college metadata returned by `get_friend_shared_colleges`.
/// Intentionally omits private `notes`, `requirements`, and `user_id`.
nonisolated struct SharedFriendCollege: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let appOpenDate: Date?
    let appDeadline: Date?
    let commonAppStatus: String?
    let progressStatus: String?
    let createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case name
        case appOpenDate = "app_open_date"
        case appDeadline = "app_deadline"
        case commonAppStatus = "common_app_status"
        case progressStatus = "progress_status"
        case createdAt = "created_at"
    }
    
    private static let iso8601WithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    
    private static let iso8601Standard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    
    private static let dateOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    
    private static func parseDate(from string: String) -> Date? {
        if let date = dateOnlyFormatter.date(from: string) { return date }
        if let date = iso8601WithFractional.date(from: string) { return date }
        if let date = iso8601Standard.date(from: string) { return date }
        return nil
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.commonAppStatus = try container.decodeIfPresent(String.self, forKey: .commonAppStatus)
        self.progressStatus = try container.decodeIfPresent(String.self, forKey: .progressStatus)
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .appOpenDate) {
            self.appOpenDate = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .appOpenDate) {
            self.appOpenDate = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .appOpenDate) {
            self.appOpenDate = Date(timeIntervalSince1970: timestamp)
        } else {
            self.appOpenDate = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .appDeadline) {
            self.appDeadline = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .appDeadline) {
            self.appDeadline = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .appDeadline) {
            self.appDeadline = Date(timeIntervalSince1970: timestamp)
        } else {
            self.appDeadline = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .createdAt) {
            self.createdAt = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .createdAt) {
            self.createdAt = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .createdAt) {
            self.createdAt = Date(timeIntervalSince1970: timestamp)
        } else {
            self.createdAt = nil
        }
    }
}

nonisolated struct Connection: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var user1Id: UUID
    var user2Id: UUID
    var status: String
    var requestedBy: UUID?
    var createdAt: Date?
    
    var isAccepted: Bool { status == "accepted" }
    var isPending: Bool { status == "pending" }
    
    enum CodingKeys: String, CodingKey {
        case id
        case user1Id = "user1_id"
        case user2Id = "user2_id"
        case status
        case requestedBy = "requested_by"
        case createdAt = "created_at"
    }
    
    init(
        id: UUID? = nil,
        user1Id: UUID,
        user2Id: UUID,
        status: String = "pending",
        requestedBy: UUID? = nil,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.user1Id = user1Id
        self.user2Id = user2Id
        self.status = status
        self.requestedBy = requestedBy
        self.createdAt = createdAt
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
    var interestLevel: Int?
    
    enum CodingKeys: String, CodingKey {
        case sharedCollegeId = "shared_college_id"
        case userId = "user_id"
        case appStatus = "app_status"
        case interestLevel = "interest_level"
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

// MARK: - Groups Feature Models

nonisolated struct Group: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var name: String
    var joinCode: String
    var createdBy: UUID
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case name
        case joinCode = "join_code"
        case createdBy = "created_by"
        case createdAt = "created_at"
    }
    
    init(
        id: UUID? = nil,
        name: String,
        joinCode: String = "",
        createdBy: UUID,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.joinCode = joinCode
        self.createdBy = createdBy
        self.createdAt = createdAt
    }
}

nonisolated struct GroupMember: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(groupId)-\(userId)" }
    var groupId: UUID
    var userId: UUID
    var role: String
    var joinedAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case groupId = "group_id"
        case userId = "user_id"
        case role
        case joinedAt = "joined_at"
    }
    
    init(
        groupId: UUID,
        userId: UUID,
        role: String = "member",
        joinedAt: Date? = nil
    ) {
        self.groupId = groupId
        self.userId = userId
        self.role = role
        self.joinedAt = joinedAt
    }
}

nonisolated struct GroupCollege: Codable, Identifiable, Hashable, Sendable {
    var id: UUID?
    var groupId: UUID
    var name: String
    var appOpenDate: Date?
    var appDeadline: Date?
    var addedBy: UUID
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case id
        case groupId = "group_id"
        case name
        case appOpenDate = "app_open_date"
        case appDeadline = "app_deadline"
        case addedBy = "added_by"
        case createdAt = "created_at"
    }
    
    init(
        id: UUID? = nil,
        groupId: UUID,
        name: String,
        appOpenDate: Date? = nil,
        appDeadline: Date? = nil,
        addedBy: UUID,
        createdAt: Date? = nil
    ) {
        self.id = id
        self.groupId = groupId
        self.name = name
        self.appOpenDate = appOpenDate
        self.appDeadline = appDeadline
        self.addedBy = addedBy
        self.createdAt = createdAt
    }
    
    private static let iso8601WithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    
    private static let iso8601Standard: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    
    private static let dateOnlyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()
    
    private static func parseDate(from string: String) -> Date? {
        if let date = dateOnlyFormatter.date(from: string) { return date }
        if let date = iso8601WithFractional.date(from: string) { return date }
        if let date = iso8601Standard.date(from: string) { return date }
        return nil
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id)
        self.groupId = try container.decode(UUID.self, forKey: .groupId)
        self.name = try container.decode(String.self, forKey: .name)
        self.addedBy = try container.decode(UUID.self, forKey: .addedBy)
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .appOpenDate) {
            self.appOpenDate = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .appOpenDate) {
            self.appOpenDate = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .appOpenDate) {
            self.appOpenDate = Date(timeIntervalSince1970: timestamp)
        } else {
            self.appOpenDate = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .appDeadline) {
            self.appDeadline = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .appDeadline) {
            self.appDeadline = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .appDeadline) {
            self.appDeadline = Date(timeIntervalSince1970: timestamp)
        } else {
            self.appDeadline = nil
        }
        
        if let date = try? container.decodeIfPresent(Date.self, forKey: .createdAt) {
            self.createdAt = date
        } else if let dateStr = try? container.decodeIfPresent(String.self, forKey: .createdAt) {
            self.createdAt = Self.parseDate(from: dateStr)
        } else if let timestamp = try? container.decodeIfPresent(Double.self, forKey: .createdAt) {
            self.createdAt = Date(timeIntervalSince1970: timestamp)
        } else {
            self.createdAt = nil
        }
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(groupId, forKey: .groupId)
        try container.encode(name, forKey: .name)
        try container.encode(addedBy, forKey: .addedBy)
        
        if let appOpenDate = appOpenDate {
            let str = Self.dateOnlyFormatter.string(from: appOpenDate)
            try container.encode(str, forKey: .appOpenDate)
        } else {
            try container.encodeNil(forKey: .appOpenDate)
        }
        
        if let appDeadline = appDeadline {
            let str = Self.dateOnlyFormatter.string(from: appDeadline)
            try container.encode(str, forKey: .appDeadline)
        } else {
            try container.encodeNil(forKey: .appDeadline)
        }
        
        if let createdAt = createdAt {
            let str = Self.iso8601Standard.string(from: createdAt)
            try container.encode(str, forKey: .createdAt)
        }
    }
}

nonisolated struct GroupCollegeProgress: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(groupCollegeId)-\(userId)" }
    var groupCollegeId: UUID
    var userId: UUID
    var appStatus: String?
    var notes: String?
    var interestLevel: Int?
    var updatedAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case groupCollegeId = "group_college_id"
        case userId = "user_id"
        case appStatus = "app_status"
        case notes
        case interestLevel = "interest_level"
        case updatedAt = "updated_at"
    }
    
    init(
        groupCollegeId: UUID,
        userId: UUID,
        appStatus: String? = "Not Started",
        notes: String? = nil,
        interestLevel: Int? = nil,
        updatedAt: Date? = nil
    ) {
        self.groupCollegeId = groupCollegeId
        self.userId = userId
        self.appStatus = appStatus
        self.notes = notes
        self.interestLevel = interestLevel
        self.updatedAt = updatedAt
    }
}

nonisolated struct GroupCollegeVote: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(groupCollegeId)-\(userId)" }
    var groupCollegeId: UUID
    var userId: UUID
    var voteValue: Int
    var createdAt: Date?
    
    enum CodingKeys: String, CodingKey {
        case groupCollegeId = "group_college_id"
        case userId = "user_id"
        case voteValue = "vote_value"
        case createdAt = "created_at"
    }
    
    init(
        groupCollegeId: UUID,
        userId: UUID,
        voteValue: Int,
        createdAt: Date? = nil
    ) {
        self.groupCollegeId = groupCollegeId
        self.userId = userId
        self.voteValue = voteValue
        self.createdAt = createdAt
    }
}
