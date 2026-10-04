import Foundation

/// Manages Supabase configuration parameters.
/// Reads credentials from a local uncommitted `Secrets.plist` or environment variables,
/// preventing sensitive keys from being exposed in source control.
enum SupabaseConfig {
    /// Fallback project URL provided for the application.
    static let defaultURL = URL(string: "https://zmpuryghgmiushftocan.supabase.co")!
    
    /// Native macOS custom URL scheme redirect for email verification and auth callbacks.
    static let authRedirectURL = URL(string: "ourunis://auth/callback")!
    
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

/*
 MARK: - Supabase Auth URL & Email Template Configuration (ourUnis)
 
 1. URL Configuration (Supabase Dashboard -> Authentication -> URL Configuration):
    - Site URL: ourunis://auth/callback
    - Redirect URLs: ourunis://auth/callback
 
 2. Confirm Signup Email Template (Supabase Dashboard -> Authentication -> Email Templates -> Confirm signup):
    - Subject: Verify your ourUnis email
    - Message Body (HTML):
 
 <div style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; max-width: 520px; margin: 0 auto; padding: 28px 24px; color: #1c1c1e;">
   <h2 style="margin: 0 0 12px 0; font-size: 22px; font-weight: 700;">Welcome to ourUnis!</h2>
   <p style="margin: 0 0 20px 0; font-size: 15px; line-height: 1.5; color: #3a3a3c;">
     Thanks for creating your account. Please verify your email to finish setting up your account.
   </p>
   <p style="margin: 0 0 24px 0;">
     <a href="{{ .ConfirmationURL }}" style="display: inline-block; background-color: #007aff; color: #ffffff; text-decoration: none; font-weight: 600; font-size: 15px; padding: 12px 22px; border-radius: 8px;">
       Verify my email
     </a>
   </p>
   <p style="margin: 0; font-size: 13px; line-height: 1.5; color: #8e8e93;">
     If you did not create an ourUnis account, you can safely ignore this email.
   </p>
 </div>
*/

