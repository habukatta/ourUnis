import Foundation
import Supabase

/// Thread-safe wrapper around Supabase's `KeychainLocalStorage` that preserves native macOS Keychain
/// persistence under a dedicated `ourUnis` service name while caching reads and deduplicating
/// redundant migration writes triggered by `SessionStorage.get()`.
final class KeychainSessionStorage: AuthLocalStorage, @unchecked Sendable {
    private let keychainStorage = KeychainLocalStorage(service: "com.ourunis.app.auth")
    private let lock = NSLock()
    private var cache: [String: Data?] = [:]
    
    func retrieve(key: String) throws -> Data? {
        // Skip obsolete v1 migration key lookup so SessionStorage.get() never queries Keychain for it.
        if key == "supabase.session" {
            return nil
        }
        
        lock.lock()
        if let cachedEntry = cache[key] {
            lock.unlock()
            return cachedEntry
        }
        lock.unlock()
        
        let retrieved = try keychainStorage.retrieve(key: key)
        
        lock.lock()
        cache[key] = .some(retrieved)
        lock.unlock()
        
        return retrieved
    }
    
    func store(key: String, value: Data) throws {
        lock.lock()
        if let existingEntry = cache[key], let existingData = existingEntry {
            if existingData == value || Self.isSameSessionTokens(existingData, value) {
                // Update in-memory representation (e.g. for StorageMigration.useDefaultEncoder)
                // without triggering a redundant SecItemUpdate Keychain prompt.
                cache[key] = .some(value)
                lock.unlock()
                return
            }
        }
        lock.unlock()
        
        try keychainStorage.store(key: key, value: value)
        
        lock.lock()
        cache[key] = .some(value)
        lock.unlock()
    }
    
    func remove(key: String) throws {
        lock.lock()
        if let existingEntry = cache[key], existingEntry == nil {
            lock.unlock()
            return
        }
        cache[key] = .some(nil)
        lock.unlock()
        
        try keychainStorage.remove(key: key)
    }
    
    private static func isSameSessionTokens(_ lhs: Data, _ rhs: Data) -> Bool {
        guard
            let lhsObj = try? JSONSerialization.jsonObject(with: lhs) as? [String: Any],
            let rhsObj = try? JSONSerialization.jsonObject(with: rhs) as? [String: Any],
            let lhsAccess = lhsObj["access_token"] as? String,
            let rhsAccess = rhsObj["access_token"] as? String,
            let lhsRefresh = lhsObj["refresh_token"] as? String,
            let rhsRefresh = rhsObj["refresh_token"] as? String
        else {
            return false
        }
        return lhsAccess == rhsAccess && lhsRefresh == rhsRefresh
    }
}

/// Centralized access point for the Supabase client.
final class SupabaseManager: @unchecked Sendable {
    /// Shared singleton instance.
    static let shared = SupabaseManager()
    
    /// Convenience accessor for the client.
    static var client: SupabaseClient {
        shared.client
    }
    
    /// The Supabase client instance.
    let client: SupabaseClient
    
    /// Returns true if a valid Supabase key has been configured.
    var isConfigured: Bool {
        SupabaseConfig.isConfigured
    }
    
    private init() {
        let url = SupabaseConfig.projectURL
        let key = SupabaseConfig.anonKey
        
        // Use a placeholder key if unconfigured so client initialization succeeds at launch.
        let effectiveKey = key.isEmpty ? "placeholder-key" : key
        
        self.client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: effectiveKey,
            options: SupabaseClientOptions(
                auth: .init(
                    storage: KeychainSessionStorage(),
                    redirectToURL: SupabaseConfig.authRedirectURL,
                    emitLocalSessionAsInitialSession: true
                )
            )
        )
        
        if !SupabaseConfig.isConfigured {
            print("⚠️ [SupabaseManager] Supabase is not configured yet. Add your anon key to Secrets.plist.")
        }
    }
}
