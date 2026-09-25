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

@Observable
@MainActor
final class AuthViewModel {
    static let shared = AuthViewModel()
    
    var isAuthenticated = false
    var currentProfile: Profile?
    var isLoading = false
    var errorMessage: String?
    var authEventSubscription: Task<Void, Never>?
    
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
            for await (_, session) in SupabaseManager.client.auth.authStateChanges {
                self.isAuthenticated = session != nil
                if session != nil {
                    await self.fetchProfile()
                } else {
                    self.currentProfile = nil
                }
            }
        }
    }
    
    func checkSession() async {
        do {
            _ = try await SupabaseManager.client.auth.session
            isAuthenticated = true
            await fetchProfile()
        } catch {
            isAuthenticated = false
        }
    }
    
    func fetchProfile() async {
        do {
            let user = try await SupabaseManager.client.auth.user()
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
        } catch {
            print("Error signing out: \(error)")
        }
    }
}

struct AuthView: View {
    @State private var email = ""
    @State private var password = ""
    @State private var isSignUp = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    
    #if DEBUG
    @State private var showingDevPasswordSheet = false
    @State private var devInputPassword = ""
    @State private var rememberInKeychain = true
    @State private var devSheetError: String? = nil
    @State private var isDevSigningIn = false
    #endif
    
    var body: some View {
        VStack(spacing: 20) {
            Text(isSignUp ? "Create Account" : "Welcome Back")
                .font(.largeTitle)
                .fontWeight(.bold)
            
            TextField("Email", text: $email)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
            
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
            
            if let errorMessage {
                Text(errorMessage)
                    .foregroundColor(.red)
                    .font(.caption)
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
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isLoading || email.isEmpty || password.isEmpty)
            
            Button(isSignUp ? "Already have an account? Sign In" : "Need an account? Sign Up") {
                isSignUp.toggle()
                errorMessage = nil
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
        .padding()
        .frame(width: 350)
    }
    
    private func authenticate() async {
        isLoading = true
        errorMessage = nil
        do {
            if isSignUp {
                try await SupabaseManager.client.auth.signUp(email: email, password: password)
            } else {
                try await SupabaseManager.client.auth.signIn(email: email, password: password)
            }
        } catch {
            errorMessage = error.localizedDescription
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
