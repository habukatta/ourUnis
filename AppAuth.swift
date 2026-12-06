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

enum AuthErrorContext {
    case signIn
    case signUp
    case resendVerification
    case verificationCallback
}

enum AuthErrorFormatter {
    static func friendlyMessage(for error: Error, context: AuthErrorContext) -> String {
        let raw = error.localizedDescription
        let lower = raw.lowercased()
        
        if lower.contains("user_already_exists") || lower.contains("already registered") || lower.contains("already been registered") {
            return "An account with this email address already exists. Please sign in instead."
        }
        if lower.contains("email_not_confirmed") || lower.contains("email not confirmed") {
            return "Please verify your email address before signing in. Check your inbox for the verification link."
        }
        if lower.contains("invalid_credentials") || lower.contains("invalid login credentials") {
            return "Incorrect email or password. Please check your credentials and try again."
        }
        if lower.contains("weak_password") || lower.contains("password should be at least") {
            return "Password must be at least 6 characters long."
        }
        if lower.contains("over_email_send_rate_limit") || lower.contains("rate limit") || lower.contains("for security purposes, you can only request this") || lower.contains("429") {
            return "Please wait a moment before requesting another verification email."
        }
        if lower.contains("otp_expired") || lower.contains("expired") || lower.contains("invalid_grant") {
            return "We couldn't verify your email. The link may have expired or already been used."
        }
        if lower.contains("unique") || lower.contains("23505") || lower.contains("idx_profiles_username_lower") {
            return "This username is already taken. Please choose another."
        }
        if lower.contains("unable to validate email") || lower.contains("invalid email") {
            return "Please enter a valid email address."
        }
        if (error as NSError).domain == NSURLErrorDomain || lower.contains("offline") || lower.contains("timed out") || lower.contains("network connection") {
            return "Unable to connect. Please check your internet connection and try again."
        }
        
        switch context {
        case .signIn:
            return "Sign in failed. Please check your email and password and try again."
        case .signUp:
            return "Could not create your account right now. Please check your details and try again."
        case .resendVerification:
            return "Could not resend the verification email right now. Please try again in a moment."
        case .verificationCallback:
            return "We couldn't verify your email. The link may have expired or already been used."
        }
    }
    
    static func isEmailNotConfirmed(_ error: Error) -> Bool {
        let lower = error.localizedDescription.lowercased()
        return lower.contains("email_not_confirmed") || lower.contains("email not confirmed")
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
    var isFetchingProfile = false
    var errorMessage: String?
    var profileErrorMessage: String?
    var authEventSubscription: Task<Void, Never>?
    
    // Email Verification & Deep Link Callback State
    var pendingVerificationEmail: String?
    var verifiedEmailForSignIn: String?
    var emailVerificationSucceeded = false
    var emailVerifiedSignInBanner: String?
    var callbackErrorMessage: String?
    var isProcessingAuthCallback = false
    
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
                if self.isProcessingAuthCallback {
                    continue
                }
                // If a session exists, check whether it is valid or expired.
                // In Supabase Swift SDK, .initialSession can emit stored local session before/during refresh attempts.
                if let session = session, !session.isExpired {
                    self.isAuthenticated = true
                    await self.fetchProfile()
                } else if event == .signedOut || session == nil || (session?.isExpired == true && event != .tokenRefreshed) {
                    self.isAuthenticated = false
                    self.currentProfile = nil
                    self.currentUserEmail = nil
                    self.profileErrorMessage = nil
                }
            }
        }
    }
    
    func showVerificationPending(for email: String) {
        self.pendingVerificationEmail = email
        self.verifiedEmailForSignIn = email
        self.emailVerificationSucceeded = false
        self.callbackErrorMessage = nil
        self.emailVerifiedSignInBanner = nil
    }
    
    /// Handles incoming `ourunis://auth/callback` URLs opened from the Supabase verification email.
    func handleIncomingURL(_ url: URL) async {
        guard let scheme = url.scheme?.lowercased(), scheme == "ourunis" else {
            return
        }
        
        let params = Self.extractURLParameters(from: url)
        
        if let errorDesc = params["error_description"] ?? params["error"] {
            let cleaned = errorDesc.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? errorDesc
            let syntheticError = NSError(domain: "AuthCallback", code: 400, userInfo: [NSLocalizedDescriptionKey: cleaned])
            self.callbackErrorMessage = AuthErrorFormatter.friendlyMessage(for: syntheticError, context: .verificationCallback)
            self.emailVerificationSucceeded = false
            return
        }
        
        isProcessingAuthCallback = true
        callbackErrorMessage = nil
        
        do {
            let session = try await SupabaseManager.client.auth.session(from: url)
            if let email = session.user.email, !email.isEmpty {
                self.verifiedEmailForSignIn = email
            }
            
            // Ensure profile row has the signup username if present in metadata
            if let metaUsername = session.user.userMetadata["username"]?.stringValue,
               !metaUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let trimmed = metaUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try? await SupabaseManager.client
                    .from("profiles")
                    .update(ProfileUsernameSyncPayload(username: trimmed, display_name: trimmed))
                    .eq("id", value: session.user.id)
                    .execute()
            }
            
            // Sign out the temporary callback session so the user sees clear verification feedback
            // and can explicitly continue to the Sign In screen.
            try? await SupabaseManager.client.auth.signOut()
            self.isAuthenticated = false
            self.currentProfile = nil
            self.currentUserEmail = nil
            self.profileErrorMessage = nil
            self.pendingVerificationEmail = nil
            self.emailVerificationSucceeded = true
        } catch {
            self.callbackErrorMessage = AuthErrorFormatter.friendlyMessage(for: error, context: .verificationCallback)
            self.emailVerificationSucceeded = false
        }
        
        isProcessingAuthCallback = false
    }
    
    private static func extractURLParameters(from url: URL) -> [String: String] {
        var result: [String: String] = [:]
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for item in components.queryItems ?? [] {
                if let value = item.value {
                    result[item.name] = value
                }
            }
            if let fragment = components.fragment, !fragment.isEmpty {
                var fragmentComponents = URLComponents()
                fragmentComponents.query = fragment
                for item in fragmentComponents.queryItems ?? [] {
                    if let value = item.value {
                        result[item.name] = value
                    }
                }
            }
        }
        return result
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
                profileErrorMessage = nil
            }
        } catch {
            isAuthenticated = false
            currentProfile = nil
            currentUserEmail = nil
            profileErrorMessage = nil
        }
    }
    
    func fetchProfile() async {
        guard !isFetchingProfile else { return }
        isFetchingProfile = true
        profileErrorMessage = nil
        defer { isFetchingProfile = false }
        
        do {
            let user = try await SupabaseManager.client.auth.user()
            self.currentUserEmail = user.email
            var profile: Profile = try await SupabaseManager.client
                .from("profiles")
                .select()
                .eq("id", value: user.id)
                .single()
                .execute()
                .value
            
            if (profile.username == nil || profile.username?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true),
               let rawMetaUsername = user.userMetadata["username"]?.stringValue {
                let validation = UsernameValidator.validate(rawMetaUsername)
                if validation.isValid,
                   (try? await SupabaseManager.client
                    .from("profiles")
                    .update(ProfileUsernameSyncPayload(username: validation.trimmed, display_name: validation.trimmed))
                    .eq("id", value: user.id)
                    .execute()) != nil {
                    profile.username = validation.trimmed
                    profile.displayName = validation.trimmed
                }
            }
            
            self.currentProfile = profile
            self.profileErrorMessage = nil
        } catch {
            print("Error fetching profile: \(error)")
            let nsError = error as NSError
            let lower = error.localizedDescription.lowercased()
            if nsError.domain == NSURLErrorDomain || lower.contains("offline") || lower.contains("timed out") || lower.contains("network connection") {
                self.profileErrorMessage = "Unable to load your profile. Check your internet connection and try again."
            } else {
                self.profileErrorMessage = "Unable to load your profile right now. Please try again."
            }
        }
    }
    
    func signOut() async {
        do {
            try await SupabaseManager.client.auth.signOut()
            isAuthenticated = false
            currentProfile = nil
            currentUserEmail = nil
            profileErrorMessage = nil
        } catch {
            print("Error signing out: \(error)")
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
        
        // 1. Check uniqueness via scoped RPC (never silently bypass verification failure)
        let isAvailable: Bool
        do {
            isAvailable = try await SupabaseManager.client
                .rpc("check_username_available", params: ["check_username": trimmed])
                .execute()
                .value
        } catch {
            throw NSError(
                domain: "Auth",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "Unable to verify username availability right now. Please check your connection and try again."]
            )
        }
        
        guard isAvailable else {
            throw NSError(domain: "Auth", code: 409, userInfo: [NSLocalizedDescriptionKey: "Username '\(trimmed)' is already taken. Please choose another."])
        }
        
        // 2. Update profile in database
        try await SupabaseManager.client
            .from("profiles")
            .update(ProfileUsernameSyncPayload(username: trimmed, display_name: trimmed))
            .eq("id", value: profile.id)
            .execute()
        
        // 3. Update local state
        self.currentProfile?.username = trimmed
        self.currentProfile?.displayName = trimmed
    }
}

private nonisolated struct ProfileUsernameSyncPayload: Encodable, Sendable {
    let username: String
    let display_name: String
}

struct AuthView: View {
    var authVM = AuthViewModel.shared
    
    // Mode
    @State private var isSignUp = false
    
    // Sign In fields
    @State private var loginEmail = ""
    
    // Sign Up fields
    @State private var username = ""
    @State private var email = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var unconfirmedEmailForPrompt: String?
    
    // Resend verification state
    @State private var isResendingVerification = false
    @State private var resendSuccessMessage: String?
    @State private var resendErrorMessage: String?
    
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
            return loginEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty
        }
    }
    
    var body: some View {
        SwiftUI.Group {
            if authVM.emailVerificationSucceeded {
                verificationSucceededView
            } else if let pendingEmail = authVM.pendingVerificationEmail {
                checkYourInboxView(for: pendingEmail)
            } else {
                authFormView
            }
        }
        .animation(AppMotion.quick, value: authVM.emailVerificationSucceeded)
        .animation(AppMotion.quick, value: authVM.pendingVerificationEmail)
    }
    
    // MARK: - 1. Dedicated "Check Your Inbox" Verification State
    
    private func checkYourInboxView(for verificationEmail: String) -> some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(AppThemeManager.shared.selectedColor.opacity(0.12))
                    .frame(width: 64, height: 64)
                
                Image(systemName: "envelope.badge.fill")
                    .font(.system(size: 28))
                    .foregroundColor(AppThemeManager.shared.selectedColor)
            }
            .padding(.top, 4)
            
            VStack(spacing: 8) {
                Text("Check your inbox")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                
                Text("We sent a verification link to:")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                
                Text(verificationEmail)
                    .font(.body)
                    .fontWeight(.semibold)
                    .foregroundColor(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                    )
                
                Text("Please verify your email before signing in.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }
            
            emailDeliveryDisclaimer
            
            if let resendSuccessMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .padding(.top, 1)
                    Text(resendSuccessMessage)
                        .foregroundColor(.green)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.1))
                .cornerRadius(8)
            }
            
            if let activeError = resendErrorMessage ?? authVM.callbackErrorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.red)
                        .padding(.top, 1)
                    Text(activeError)
                        .foregroundColor(.red)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1))
                .cornerRadius(8)
            }
            
            VStack(spacing: 10) {
                Button(action: {
                    Task {
                        await resendVerificationEmail(to: verificationEmail)
                    }
                }) {
                    if isResendingVerification {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Sending verification email...")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        Label("Resend verification email", systemImage: "arrow.clockwise")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isResendingVerification)
                
                Button(action: {
                    returnToSignIn(prefillEmail: verificationEmail)
                }) {
                    Text("Back to Sign In")
                        .fontWeight(.medium)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isResendingVerification)
            }
        }
        .padding(24)
        .frame(width: 400)
    }
    
    private var emailDeliveryDisclaimer: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "envelope.badge.shield.half.filled")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.top, 1)
            
            Text("Confirmation emails are sent from **watanmun.online**. If it doesn't arrive within a minute, please check your **Spam** or **Junk** folder.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
    }
    
    // MARK: - 2. Email Verification Succeeded Callback View
    
    private var verificationSucceededView: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.14))
                    .frame(width: 64, height: 64)
                
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 32))
                    .foregroundColor(.green)
            }
            .padding(.top, 4)
            
            VStack(spacing: 8) {
                Text("Email Verified!")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                
                Text("Your email address has been verified. You can now sign in to your ourUnis account.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                
                if let verifiedEmail = authVM.verifiedEmailForSignIn, !verifiedEmail.isEmpty {
                    Text(verifiedEmail)
                        .font(.callout)
                        .fontWeight(.semibold)
                        .foregroundColor(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(8)
                }
            }
            
            Button(action: {
                let targetEmail = authVM.verifiedEmailForSignIn ?? ""
                authVM.emailVerifiedSignInBanner = "Email verified successfully. Please sign in below."
                returnToSignIn(prefillEmail: targetEmail)
            }) {
                Text("Continue to Sign In")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(24)
        .frame(width: 400)
    }
    
    // MARK: - 3. Sign In / Sign Up Form View
    
    private var authFormView: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text(isSignUp ? "Create Account" : "Welcome Back")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                
                Text(isSignUp ? "Choose a unique username and verify your email to get started." : "Sign in with your email and password.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.bottom, 4)
            
            if !isSignUp, let verifiedBanner = authVM.emailVerifiedSignInBanner {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .padding(.top, 1)
                    Text(verifiedBanner)
                        .foregroundColor(.green)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.green.opacity(0.1))
                .cornerRadius(8)
            }
            
            if let callbackErr = authVM.callbackErrorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.red)
                        .padding(.top, 1)
                    Text(callbackErr)
                        .foregroundColor(.red)
                        .font(.caption)
                        .multilineTextAlignment(.leading)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1))
                .cornerRadius(8)
            }
            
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
                            .disabled(isLoading)
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Email Address")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        TextField("name@example.com", text: $email)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .disabled(isLoading)
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Password")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        SecureField("At least 6 characters", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isLoading)
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Confirm Password")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        SecureField("Re-enter your password", text: $confirmPassword)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isLoading)
                    }
                    
                    Text("You'll receive a confirmation email from **watanmun.online** — check Spam or Junk if it doesn't arrive within a minute.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                // Sign In Form (Email + Password only)
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Email Address")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        TextField("name@example.com", text: $loginEmail)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .disabled(isLoading)
                    }
                    
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Password")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        SecureField("Password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isLoading)
                    }
                }
            }
            
            if let errorMessage {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundColor(.red)
                            .padding(.top, 1)
                        Text(errorMessage)
                            .foregroundColor(.red)
                            .font(.caption)
                            .multilineTextAlignment(.leading)
                    }
                    
                    if let unconfirmedEmail = unconfirmedEmailForPrompt {
                        Button("Resend verification email") {
                            resendSuccessMessage = nil
                            resendErrorMessage = nil
                            authVM.showVerificationPending(for: unconfirmedEmail)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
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
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(isSignUp ? "Creating account..." : "Signing in...")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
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
                withAnimation(AppMotion.quick) {
                    isSignUp.toggle()
                    errorMessage = nil
                    unconfirmedEmailForPrompt = nil
                    authVM.callbackErrorMessage = nil
                    authVM.emailVerifiedSignInBanner = nil
                }
            }
            .buttonStyle(.plain)
            .foregroundColor(.blue)
            .disabled(isLoading)
            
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
    
    // MARK: - Actions
    
    private func returnToSignIn(prefillEmail: String) {
        resendSuccessMessage = nil
        resendErrorMessage = nil
        errorMessage = nil
        unconfirmedEmailForPrompt = nil
        authVM.callbackErrorMessage = nil
        authVM.pendingVerificationEmail = nil
        authVM.emailVerificationSucceeded = false
        if !prefillEmail.isEmpty {
            loginEmail = prefillEmail
        }
        password = ""
        confirmPassword = ""
        isSignUp = false
    }
    
    private func resendVerificationEmail(to targetEmail: String) async {
        isResendingVerification = true
        resendSuccessMessage = nil
        resendErrorMessage = nil
        authVM.callbackErrorMessage = nil
        defer { isResendingVerification = false }
        
        do {
            try await SupabaseManager.client.auth.resend(
                email: targetEmail,
                type: .signup,
                emailRedirectTo: SupabaseConfig.authRedirectURL
            )
            resendSuccessMessage = "Verification email sent! Please check your inbox and spam folder."
        } catch {
            resendErrorMessage = AuthErrorFormatter.friendlyMessage(for: error, context: .resendVerification)
        }
    }
    
    private func isValidEmailFormat(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@")
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else {
            return false
        }
        return !trimmed.contains(" ")
    }
    
    private func authenticate() async {
        isLoading = true
        errorMessage = nil
        unconfirmedEmailForPrompt = nil
        authVM.callbackErrorMessage = nil
        authVM.emailVerifiedSignInBanner = nil
        defer { isLoading = false }
        
        do {
            if isSignUp {
                // 1. Validate Username
                let (isUserValid, userError, trimmedUser) = UsernameValidator.validate(username)
                guard isUserValid else {
                    errorMessage = userError
                    return
                }
                
                // 2. Validate Email
                let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isValidEmailFormat(trimmedEmail) else {
                    errorMessage = "Please enter a valid email address."
                    return
                }
                
                // 3. Validate Password & Confirmation
                guard password.count >= 6 else {
                    errorMessage = "Password must be at least 6 characters long."
                    return
                }
                guard password == confirmPassword else {
                    errorMessage = "Passwords do not match."
                    return
                }
                
                // 4. Check username availability via RPC (do not ignore verification failures)
                let isAvailable: Bool
                do {
                    isAvailable = try await SupabaseManager.client
                        .rpc("check_username_available", params: ["check_username": trimmedUser])
                        .execute()
                        .value
                } catch {
                    errorMessage = "Unable to verify username availability right now. Please check your connection and try again."
                    return
                }
                
                guard isAvailable else {
                    errorMessage = "Username '\(trimmedUser)' is already taken. Please choose another."
                    return
                }
                
                // 5. Perform Supabase Sign Up with username in user metadata and native callback redirect
                let response = try await SupabaseManager.client.auth.signUp(
                    email: trimmedEmail,
                    password: password,
                    data: ["username": .string(trimmedUser)],
                    redirectTo: SupabaseConfig.authRedirectURL
                )
                
                // Detect obfuscated duplicate-email signup response when email confirmation is enabled
                if let identities = response.user.identities, identities.isEmpty {
                    errorMessage = "An account with this email address already exists. Please sign in instead."
                    return
                }
                
                // 6. Handle session vs. pending email verification
                if response.session != nil {
                    let userId = response.user.id
                    _ = try? await SupabaseManager.client
                        .from("profiles")
                        .update(ProfileUsernameSyncPayload(
                            username: trimmedUser,
                            display_name: trimmedUser
                        ))
                        .eq("id", value: userId)
                        .execute()
                } else {
                    // Email confirmation is required: transition immediately to the verification screen
                    password = ""
                    confirmPassword = ""
                    resendSuccessMessage = nil
                    resendErrorMessage = nil
                    authVM.showVerificationPending(for: trimmedEmail)
                }
            } else {
                let trimmedEmail = loginEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedEmail.isEmpty else {
                    errorMessage = "Please enter your email address."
                    return
                }
                guard isValidEmailFormat(trimmedEmail) else {
                    errorMessage = "Please enter a valid email address."
                    return
                }
                guard !password.isEmpty else {
                    errorMessage = "Please enter your password."
                    return
                }
                
                try await SupabaseManager.client.auth.signIn(email: trimmedEmail, password: password)
            }
        } catch {
            errorMessage = AuthErrorFormatter.friendlyMessage(
                for: error,
                context: isSignUp ? .signUp : .signIn
            )
            if !isSignUp && AuthErrorFormatter.isEmailNotConfirmed(error) {
                unconfirmedEmailForPrompt = loginEmail.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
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
