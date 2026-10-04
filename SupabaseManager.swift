import Foundation
import Supabase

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
                    redirectToURL: SupabaseConfig.authRedirectURL
                )
            )
        )
        
        if !SupabaseConfig.isConfigured {
            print("⚠️ [SupabaseManager] Supabase is not configured yet. Add your anon key to Secrets.plist.")
        }
    }
}
