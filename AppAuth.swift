import SwiftUI
import Supabase
import Observation
#if DEBUG
import Security

enum DevAccountPasswordResolver {
    static let keychainService = "com.luh.app.devaccount"
    static let keychainAccount = "devdevluh@gmail.com"
    
    static func getPassword() -> String? {
        // 1. Check environment variable from Xcode Scheme
        if let envPass = ProcessInfo.processInfo.environment["DEV_ACCOUNT_PASSWORD"], !envPass.isEmpty {
            return envPass
        }
        
        // 2. Check local macOS Keychain
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let pass = String(data: data, encoding: .utf8),
           !pass.isEmpty {
            return pass
        }
        return nil
    }
    
    static func savePasswordToKeychain(_ pass: String) {
        guard let data = pass.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
        
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: data
        ]
        SecItemAdd(attributes as CFDictionary, nil)
    }
}
#endif

enum UsernameValidator {
    static func validate(_ raw: String) -> (isValid: Bool, error: String?, trimmed: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return (false, "Username is required.", trimmed)
        }
        if trimmed.count < 3 {
            return (false, "Username must be at least 3 characters long.", trimmed)
        }
        if trimmed.count > 20 {
            return (false, "Username cannot exceed 20 characters.", trimmed)
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        if trimmed.unicodeScalars.contains(where: { !allowed.contains($0) }) {
            return (false, "Username can only contain letters, numbers, and underscores.", trimmed)
        }
        if trimmed.hasPrefix("_") || trimmed.hasSuffix("_") {
            return (false, "Username cannot begin or end with an underscore.", trimmed)
        }
        return (true, nil, trimmed)
    }
}

@Observable
@MainActor
final class AuthViewModel {
    static let shared = AuthViewModel()
    
    var isAuthenticated = false
    var currentProfile: Profile?
    var currentUserEmail: String?
    var isLoading = false
    var errorMessage: String?
    var authEventSubscription: Task<Void, Never>?
    
    /// True when the user is logged in but has not yet chosen a username.
    var needsUsernameSetup: Bool {
        guard isAuthenticated, let profile = currentProfile else { return false }
        guard let username = profile.username else { return true }
        return username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    #if DEBUG
    func authenticateDevAccount(password: String) async throws {
        isLoading = true
        errorMessage = nil
        do {
            try await SupabaseManager.client.auth.signIn(email: "devdevluh@gmail.com", password: password)
            // authStateChanges listener will automatically handle session updates and fetch profile
        } catch {
            errorMessage = "Dev sign-in failed: \(error.localizedDescription)"
            isLoading = false
            throw error
        }
        isLoading = false
    }
    #endif
    
    private init() {
        authEventSubscription = Task {
            for await (event, session) in SupabaseManager.client.auth.authStateChanges {
                // If a session exists, check whether it is valid or expired.
                // In Supabase Swift SDK, .initialSession can emit stored local session before/during refresh attempts.
                if let session = session, !session.isExpired {
                    self.isAuthenticated = true
                    await self.fetchProfile()
                } else if event == .signedOut || session == nil || (session?.isExpired == true && event != .tokenRefreshed) {
                    self.isAuthenticated = false
                    self.currentProfile = nil
                    self.currentUserEmail = nil
                }
            }
        }
    }
    
    func checkSession() async {
        do {
            let session = try await SupabaseManager.client.auth.session
            if !session.isExpired {
                isAuthenticated = true
                await fetchProfile()
            } else {
                isAuthenticated = false
                currentProfile = nil
                currentUserEmail = nil
            }
        } catch {
            isAuthenticated = false
            currentProfile = nil
            currentUserEmail = nil
        }
    }
    
    func fetchProfile() async {
        do {
            let user = try await SupabaseManager.client.auth.user()
            self.currentUserEmail = user.email
            let profile: Profile = try await SupabaseManager.client
                .from("profiles")
                .select()
                .eq("id", value: user.id)
                .single()
                .execute()
                .value
            self.currentProfile = profile
        } catch {
            print("Error fetching profile: \(error)")
        }
    }
    
    func signOut() async {
        do {
            try await SupabaseManager.client.auth.signOut()
            isAuthenticated = false
            currentProfile = nil
            currentUserEmail = nil
        } catch {
            print("Error signing out: \(error)")
        }
    }
    
    /// Resolves a username to its associated account email via database RPC function.
    func resolveEmail(forUsername username: String) async throws -> String {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        
        do {
            let result: String? = try await SupabaseManager.client
                .rpc("get_email_for_username", params: ["lookup_username": trimmed])
                .execute()
                .value
            
            if let result = result, !result.isEmpty {
                return result
            } else {
                throw NSError(domain: "Auth", code: 404, userInfo: [
                    NSLocalizedDescriptionKey: "No account found with username '\(trimmed)'. Please check your username or sign in with your email address."
                ])
            }
        } catch let err as NSError where err.domain == "Auth" {
            throw err
        } catch {
            let desc = error.localizedDescription
            if desc.localizedCaseInsensitiveContains("function") || desc.localizedCaseInsensitiveContains("not found") || desc.localizedCaseInsensitiveContains("get_email_for_username") {
                throw NSError(domain: "Auth", code: 501, userInfo: [
                    NSLocalizedDescriptionKey: "Username sign-in requires the database migration to be run in Supabase. Please sign in with your account email or apply the SQL migration."
                ])
            }
            throw error
        }
    }
    
    /// Updates the user's username after verifying uniqueness and valid format.
    func updateUsername(_ newUsername: String) async throws {
        guard let profile = currentProfile else {
            throw NSError(domain: "Auth", code: 401, userInfo: [NSLocalizedDescriptionKey: "You must be signed in to update your username."])
        }
        let (isValid, validationError, trimmed) = UsernameValidator.validate(newUsername)
        guard isValid else {
            throw NSError(domain: "Auth", code: 400, userInfo: [NSLocalizedDescriptionKey: validationError ?? "Invalid username."])
        }
        
        // 1. Check uniqueness among other profiles
        let existing: [Profile] = try await SupabaseManager.client
            .from("profiles")
            .select()
            .ilike("username", pattern: trimmed)
            .neq("id", value: profile.id)
            .execute()
            .value
        
        guard existing.isEmpty else {
            throw NSError(domain: "Auth", code: 409, userInfo: [NSLocalizedDescriptionKey: "Username '\(trimmed)' is already taken. Please choose another."])
        }
        
        // 2. Update profile in database
        struct ProfileUsernameUpdate: Encodable {
            let username: String
            let display_name: String
        }
        
        try await SupabaseManager.client
            .from("profiles")
            .update(ProfileUsernameUpdate(username: trimmed, display_name: trimmed))
            .eq("id", value: profile.id)
            .execute()
        
        // 3. Update local state
        self.currentProfile?.username = trimmed
        self.currentProfile?.displayName = trimmed
    }
}

struct AuthView: View {
    // Mode
    @State private var isSignUp = false
    
    // Sign In fields
    @State private var loginIdentifier = "" // Accepts Email or Username
    
    // Sign Up fields
    @State private var username = ""
    @State private var email = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    
    @State private var isLoading = false
    @State private var errorMessage: String?
    
    #if DEBUG
    @State private var showingDevPasswordSheet = false
    @State private var devInputPassword = ""
    @State private var rememberInKeychain = true
    @State private var devSheetError: String? = nil
    @State private var isDevSigningIn = false
    #endif
    
    private var isSubmitDisabled: Bool {
        if isSignUp {
            return username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                   email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                   password.isEmpty ||
                   confirmPassword.isEmpty
        } else {
            return loginIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty
        }
    }
    
    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text(isSignUp ? "Create Account" : "Welcome Back")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                
                Text(isSignUp ? "Choose a unique username and password to get started." : "Sign in with your email or username.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.bottom, 4)
            
            if isSignUp {
                // Sign Up Form
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Username")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        TextField("e.g. alex_smith", text: $username)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Email Address")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        TextField("name@example.com", text: $email)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Password")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        SecureField("At least 6 characters", text: $password)
                            .textFieldStyle(.roundedBorder)
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Confirm Password")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        SecureField("Re-enter your password", text: $confirmPassword)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            } else {
                // Sign In Form
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Email or Username")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        TextField("Email address or username", text: $loginIdentifier)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Password")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        SecureField("Password", text: $password)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
            
            if let errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.red)
                        .padding(.top, 1)
                    Text(errorMessage)
                        .foregroundColor(.red)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            
            Button(action: {
                Task {
                    await authenticate()
                }
            }) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(isSignUp ? "Sign Up" : "Sign In")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isLoading || isSubmitDisabled)
            
            Button(isSignUp ? "Already have an account? Sign In" : "Need an account? Sign Up") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isSignUp.toggle()
                    errorMessage = nil
                }
            }
            .buttonStyle(.plain)
            .foregroundColor(.blue)
            
            #if DEBUG
            Divider()
                .padding(.vertical, 4)
            
            VStack(spacing: 6) {
                Button(action: {
                    handleDevBypassAction()
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "wrench.and.screwdriver")
                        Text("Dev Bypass (Local Testing)")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(isLoading || AuthViewModel.shared.isLoading)
                
                Text("DEBUG ONLY • Authenticates real dev account (devdevluh@gmail.com)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .sheet(isPresented: $showingDevPasswordSheet) {
                devPasswordSheetView
            }
            #endif
        }
        .padding(24)
        .frame(width: 380)
    }
    
    private func authenticate() async {
        isLoading = true
        errorMessage = nil
        
        do {
            if isSignUp {
                // 1. Validate Username
                let (isUserValid, userError, trimmedUser) = UsernameValidator.validate(username)
                guard isUserValid else {
                    errorMessage = userError
                    isLoading = false
                    return
                }
                
                // 2. Validate Email
                let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedEmail.isEmpty, trimmedEmail.contains("@"), trimmedEmail.contains(".") else {
                    errorMessage = "Please enter a valid email address."
                    isLoading = false
                    return
                }
                
                // 3. Validate Password & Confirmation
                guard password.count >= 6 else {
                    errorMessage = "Password must be at least 6 characters long."
                    isLoading = false
                    return
                }
                guard password == confirmPassword else {
                    errorMessage = "Passwords do not match."
                    isLoading = false
                    return
                }
                
                // 4. Check username availability via RPC (if function exists)
                if let isAvailable: Bool = try? await SupabaseManager.client
                    .rpc("check_username_available", params: ["check_username": trimmedUser])
                    .execute()
                    .value, !isAvailable {
                    errorMessage = "Username '\(trimmedUser)' is already taken. Please choose another."
                    isLoading = false
                    return
                }
                
                // 5. Perform Supabase Sign Up with username in user metadata
                let response = try await SupabaseManager.client.auth.signUp(
                    email: trimmedEmail,
                    password: password,
                    data: ["username": .string(trimmedUser)]
                )
                
                // 6. Ensure profile row is also updated with username
                let userId = response.user.id
                struct ProfileInitial: Encodable {
                    let username: String
                    let display_name: String
                }
                do {
                    try await SupabaseManager.client
                        .from("profiles")
                        .update(ProfileInitial(
                            username: trimmedUser,
                            display_name: trimmedUser
                        ))
                        .eq("id", value: userId)
                        .execute()
                } catch {
                    errorMessage = "Account created, but your username could not be saved: \(error.localizedDescription)"
                    return
                }
            } else {
                let trimmedIdentifier = loginIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedIdentifier.isEmpty else {
                    errorMessage = "Please enter your email or username."
                    isLoading = false
                    return
                }
                
                if trimmedIdentifier.contains("@") {
                    // Sign in with email
                    try await SupabaseManager.client.auth.signIn(email: trimmedIdentifier, password: password)
                } else {
                    // Sign in with username -> resolve to email
                    let resolvedEmail = try await AuthViewModel.shared.resolveEmail(forUsername: trimmedIdentifier)
                    try await SupabaseManager.client.auth.signIn(email: resolvedEmail, password: password)
                }
            }
        } catch {
            let msg = error.localizedDescription
            if msg.localizedCaseInsensitiveContains("unique") || msg.localizedCaseInsensitiveContains("23505") {
                errorMessage = "This username is already taken. Please choose another."
            } else {
                errorMessage = msg
            }
        }
        
        isLoading = false
    }
    
    #if DEBUG
    private func handleDevBypassAction() {
        if let resolvedPassword = DevAccountPasswordResolver.getPassword() {
            Task {
                do {
                    try await AuthViewModel.shared.authenticateDevAccount(password: resolvedPassword)
                } catch {
                    errorMessage = "Dev sign-in failed: \(error.localizedDescription)"
                    showingDevPasswordSheet = true
                }
            }
        } else {
            devSheetError = nil
            showingDevPasswordSheet = true
        }
    }
    
    private var devPasswordSheetView: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Development Account Sign-In")
                    .font(.headline)
                
                Text("Authenticating with real Supabase development account:\n**devdevluh@gmail.com**")
                    .font(.callout)
                    .foregroundColor(.secondary)
                
                SecureField("Enter dev account password", text: $devInputPassword)
                    .textFieldStyle(.roundedBorder)
                
                Toggle("Remember in macOS Keychain", isOn: $rememberInKeychain)
                    .font(.subheadline)
                
                Text("Tip: You can also set **DEV_ACCOUNT_PASSWORD** in your Xcode Scheme Environment Variables to sign in with a single click without prompting.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                
                if let devSheetError {
                    Text(devSheetError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                
                Spacer()
            }
            .padding()
            .frame(width: 380, height: 260)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingDevPasswordSheet = false
                    }
                    .disabled(isDevSigningIn)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sign In") {
                        Task {
                            isDevSigningIn = true
                            devSheetError = nil
                            do {
                                try await AuthViewModel.shared.authenticateDevAccount(password: devInputPassword)
                                if rememberInKeychain {
                                    DevAccountPasswordResolver.savePasswordToKeychain(devInputPassword)
                                }
                                showingDevPasswordSheet = false
                            } catch {
                                devSheetError = error.localizedDescription
                            }
                            isDevSigningIn = false
                        }
                    }
                    .disabled(devInputPassword.isEmpty || isDevSigningIn)
                }
            }
        }
    }
    #endif
}
