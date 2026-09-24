import Foundation

/// Manages Supabase configuration parameters.
/// Reads credentials from a local uncommitted `Secrets.plist` or environment variables,
/// preventing sensitive keys from being exposed in source control.
enum SupabaseConfig {
    /// Fallback project URL provided for the application.
    static let defaultURL = URL(string: "https://zmpuryghgmiushftocan.supabase.co")!
    
    /// The active Supabase project URL.
    static var projectURL: URL {
        if let envUrl = ProcessInfo.processInfo.environment["SUPABASE_URL"],
           let url = URL(string: envUrl) {
            return url
        }
        
        if let dict = loadSecretsDictionary(),
           let urlString = dict["SUPABASE_URL"] as? String,
           let url = URL(string: urlString) {
            return url
        }
        
        return defaultURL
    }
    
    /// The active Supabase anon (public) key.
    static var anonKey: String {
        if let envKey = ProcessInfo.processInfo.environment["SUPABASE_ANON_KEY"], !envKey.isEmpty {
            return envKey
        }
        
        if let dict = loadSecretsDictionary(),
           let key = dict["SUPABASE_ANON_KEY"] as? String,
           !key.isEmpty {
            return key
        }
        
        return ""
    }
    
    /// Returns true if a real Supabase key has been configured.
    static var isConfigured: Bool {
        let key = anonKey
        return !key.isEmpty && key != "PASTE_YOUR_SUPABASE_ANON_KEY_HERE"
    }
    
    /// Loads key-value pairs from `Secrets.plist` or its template.
    private static func loadSecretsDictionary() -> [String: Any]? {
        let candidates = [
            Bundle.main.url(forResource: "Secrets", withExtension: "plist"),
            Bundle.main.url(forResource: "Secrets", withExtension: "plist.template")
        ].compactMap { $0 }
        
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                return plist
            }
        }
        
        return nil
    }
}
