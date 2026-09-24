import SwiftUI
import Supabase
import Observation

@Observable
@MainActor
final class AuthViewModel {
    static let shared = AuthViewModel()
    
    var isAuthenticated = false
    var currentProfile: Profile?
    var isLoading = false
    var errorMessage: String?
    var authEventSubscription: Task<Void, Never>?
    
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
                // Assuming sign up auto signs in if email confirmation is disabled
            } else {
                try await SupabaseManager.client.auth.signIn(email: email, password: password)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}
