import SwiftUI
import Supabase

struct ContentView: View {

    var authVM = AuthViewModel.shared
    var themeManager = AppThemeManager.shared

    var body: some View {

        SwiftUI.Group {

            if authVM.isAuthenticated {

                MainNavigationView()

            } else {

                AuthView()

            }

        }
        .tint(themeManager.selectedColor)
        .task {

            await authVM.checkSession()

        }

    }

}

@Observable
@MainActor
final class AppThemeManager {
    static let shared = AppThemeManager()
    
    struct PresetColor: Identifiable {
        let id: String
        let name: String
        let color: Color
    }
    
    static let presets: [PresetColor] = [
        PresetColor(id: "blue", name: "Ocean Blue", color: Color(.sRGB, red: 0.0, green: 0.478, blue: 1.0, opacity: 1.0)),
        PresetColor(id: "indigo", name: "Indigo", color: .indigo),
        PresetColor(id: "purple", name: "Purple", color: .purple),
        PresetColor(id: "teal", name: "Teal", color: .teal),
        PresetColor(id: "green", name: "Emerald", color: .green),
        PresetColor(id: "orange", name: "Amber", color: .orange),
        PresetColor(id: "pink", name: "Rose", color: .pink)
    ]
    
    private static let hexStorageKey = "app_custom_accent_hex"
    private static let defaultHex = "#007AFF"
    
    var selectedColor: Color {
        didSet {
            guard !isUpdatingFromReset else { return }
            if let hex = Self.hexString(from: selectedColor) {
                UserDefaults.standard.set(hex, forKey: Self.hexStorageKey)
            }
        }
    }
    
    var hasCustomColor: Bool {
        UserDefaults.standard.string(forKey: Self.hexStorageKey) != nil
    }
    
    private var isUpdatingFromReset = false
    
    private init() {
        if let savedHex = UserDefaults.standard.string(forKey: Self.hexStorageKey),
           let parsed = Self.color(fromHex: savedHex) {
            self.selectedColor = parsed
        } else {
            self.selectedColor = Self.color(fromHex: Self.defaultHex) ?? .blue
        }
    }
    
    func resetToDefault() {
        isUpdatingFromReset = true
        UserDefaults.standard.removeObject(forKey: Self.hexStorageKey)
        selectedColor = Self.color(fromHex: Self.defaultHex) ?? .blue
        isUpdatingFromReset = false
    }
    
    private static func hexString(from color: Color) -> String? {
        guard let nsColor = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        let r = Int(round(nsColor.redComponent * 255))
        let g = Int(round(nsColor.greenComponent * 255))
        let b = Int(round(nsColor.blueComponent * 255))
        let a = Int(round(nsColor.alphaComponent * 255))
        return String(format: "#%02X%02X%02X%02X", r, g, b, a)
    }
    
    private static func color(fromHex hex: String) -> Color? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            let r = Double((value >> 16) & 0xFF) / 255.0
            let g = Double((value >> 8) & 0xFF) / 255.0
            let b = Double(value & 0xFF) / 255.0
            return Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        } else {
            let r = Double((value >> 24) & 0xFF) / 255.0
            let g = Double((value >> 16) & 0xFF) / 255.0
            let b = Double((value >> 8) & 0xFF) / 255.0
            let a = Double(value & 0xFF) / 255.0
            return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
        }
    }
}

enum AppMotion {
    static let micro = Animation.easeOut(duration: 0.10)
    static let quick = Animation.easeOut(duration: 0.14)
    static let transition = Animation.snappy(duration: 0.18, extraBounce: 0)
}

struct CopyCodeButton: View {
    let textToCopy: String
    var idleTitle: String = "Copy Code"
    var copiedTitle: String = "Copied!"
    var isProminent: Bool = false
    var controlSize: ControlSize = .regular
    var font: Font? = nil
    
    @State private var isCopied = false
    @State private var resetTask: Task<Void, Never>?
    
    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(textToCopy, forType: .string)
            
            resetTask?.cancel()
            withAnimation(AppMotion.quick) {
                isCopied = true
            }
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(AppMotion.quick) {
                        isCopied = false
                    }
                }
            }
        } label: {
            ZStack {
                // Reserve the wider of the two states so resetting never causes layout jumps
                copyLabelRow(title: idleTitle, systemImage: "doc.on.doc")
                    .hidden()
                copyLabelRow(title: copiedTitle, systemImage: "checkmark")
                    .hidden()
                
                HStack(spacing: 6) {
                    ZStack {
                        Image(systemName: "doc.on.doc").hidden()
                        Image(systemName: "checkmark").hidden()
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    
                    Text(isCopied ? copiedTitle : idleTitle)
                        .contentTransition(.identity)
                }
            }
            .font(font)
            .padding(.horizontal, 4)
        }
        .modifier(CopyButtonStyleModifier(isProminent: isProminent, isCopied: isCopied))
        .controlSize(controlSize)
        .disabled(textToCopy.isEmpty)
        .onDisappear {
            resetTask?.cancel()
        }
    }
    
    private func copyLabelRow(title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title)
        }
    }
}

struct DetailHeaderCircleButton: View {
    let title: String
    let systemImage: String
    var isProminent: Bool = false
    var isDisabled: Bool = false
    var controlSize: ControlSize = .regular
    let action: () -> Void
    
    @State private var isHovered = false
    
    private var diameter: CGFloat {
        switch controlSize {
        case .mini: return 22
        case .small: return 26
        case .regular: return 30
        case .large: return 36
        case .extraLarge: return 42
        @unknown default: return 30
        }
    }
    
    private var iconSize: CGFloat {
        switch controlSize {
        case .mini: return 10
        case .small: return 11.5
        case .regular: return 13
        case .large: return 15.5
        case .extraLarge: return 18
        @unknown default: return 13
        }
    }
    
    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
                .frame(width: diameter, height: diameter)
        }
        .buttonStyle(
            DetailHeaderCircleButtonStyle(
                isProminent: isProminent,
                isHovered: isHovered && !isDisabled,
                isDisabled: isDisabled
            )
        )
        .contentShape(Circle())
        .disabled(isDisabled)
        .onHover { hovering in
            withAnimation(.spring(response: 0.25, dampingFraction: 0.6)) {
                isHovered = hovering
            }
        }
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct DetailHeaderCircleButtonStyle: ButtonStyle {
    let isProminent: Bool
    let isHovered: Bool
    let isDisabled: Bool
    
    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed && !isDisabled
        let scale: CGFloat = isPressed ? 0.92 : (isHovered ? 1.07 : 1.0)
        
        configuration.label
            .foregroundStyle(isProminent ? Color.white : Color.primary)
            .background {
                ZStack {
                    Circle()
                        .fill(.regularMaterial)
                    
                    if isProminent {
                        Circle()
                            .fill(AppThemeManager.shared.selectedColor.opacity(isPressed ? 0.95 : (isHovered ? 0.88 : 0.80)))
                    } else if isPressed {
                        Circle()
                            .fill(Color.primary.opacity(0.12))
                    } else if isHovered {
                        Circle()
                            .fill(Color.primary.opacity(0.06))
                    }
                    
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(isProminent ? 0.32 : 0.28),
                                    Color.clear
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                }
            }
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(isPressed ? 0.04 : 0.09), radius: isPressed ? 1 : 2.5, x: 0, y: 1)
            .opacity(isDisabled ? 0.45 : 1.0)
            .scaleEffect(scale)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isPressed)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isHovered)
    }
}

struct DetailTabHeader<Trailing: View>: View {
    let title: String
    let backTitle: String?
    let backButtonSize: ControlSize
    let onBack: (() -> Void)?
    @ViewBuilder var trailing: () -> Trailing
    
    init(
        title: String,
        backTitle: String? = nil,
        backButtonSize: ControlSize = .regular,
        onBack: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.backTitle = backTitle
        self.backButtonSize = backButtonSize
        self.onBack = onBack
        self.trailing = trailing
    }
    
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                if let onBack {
                    DetailHeaderCircleButton(
                        title: backTitle.map { "Back to \($0)" } ?? "Back",
                        systemImage: "chevron.left",
                        controlSize: backButtonSize,
                        action: onBack
                    )
                }
                
                Text(title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                
                Spacer(minLength: 12)
                
                trailing()
            }
            .padding(.horizontal, 24)
            .frame(height: 58)
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
        }
    }
}

extension DetailTabHeader where Trailing == EmptyView {
    init(title: String, backTitle: String? = nil, backButtonSize: ControlSize = .regular, onBack: (() -> Void)? = nil) {
        self.init(title: title, backTitle: backTitle, backButtonSize: backButtonSize, onBack: onBack) {
            EmptyView()
        }
    }
}

private struct CopyButtonStyleModifier: ViewModifier {
    let isProminent: Bool
    let isCopied: Bool
    
    func body(content: Content) -> some View {
        if isProminent {
            content
                .buttonStyle(.borderedProminent)
                .tint(isCopied ? .green : AppThemeManager.shared.selectedColor)
                .foregroundColor(.white)
        } else {
            content
                .buttonStyle(.bordered)
                .tint(isCopied ? .green : nil)
                .foregroundColor(isCopied ? .green : .primary)
        }
    }
}

private enum SidebarItem: String, Hashable, CaseIterable {
    case tasks
    case myColleges
    case sharedColleges
    case profile
    case appSettings
    
    var title: String {
        switch self {
        case .tasks: return "Daily Tasks"
        case .myColleges: return "My Colleges"
        case .sharedColleges: return "Shared Colleges"
        case .profile: return "Profile"
        case .appSettings: return "App Settings"
        }
    }
    
    var systemImage: String {
        switch self {
        case .tasks: return "checklist"
        case .myColleges: return "building.columns"
        case .sharedColleges: return "person.2"
        case .profile: return "person.crop.circle"
        case .appSettings: return "gearshape"
        }
    }
}

struct MainNavigationView: View {
    var authVM = AuthViewModel.shared
    var themeManager = AppThemeManager.shared
    @State private var selectedItem: SidebarItem? = nil
    @State private var hoveredItem: SidebarItem? = nil
    @State private var myCollegesResetId = UUID()
    @State private var sharedCollegesResetId = UUID()
    @Namespace private var sidebarIndicatorNS
    
    var body: some View {
        VStack(spacing: 0) {
            if authVM.currentProfile == nil, let profileError = authVM.profileErrorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    
                    Text(profileError)
                        .font(.callout)
                        .foregroundColor(.primary)
                    
                    Spacer()
                    
                    if authVM.isFetchingProfile {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("Retry") {
                            Task { await authVM.fetchProfile() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
                .overlay(alignment: .bottom) {
                    Divider()
                }
            }
            
            HSplitView {
                List {
                    Section("Planner") {
                        sidebarRow(.tasks)
                    }
                    
                    Section("Colleges") {
                        sidebarRow(.myColleges)
                        sidebarRow(.sharedColleges)
                    }
                    
                    Section("Settings") {
                        sidebarRow(.profile, showsSetupBadge: authVM.needsUsernameSetup)
                        sidebarRow(.appSettings)
                    }
                }
                .listStyle(.sidebar)
                .frame(minWidth: 205, idealWidth: 215, maxWidth: 245)
                
                // Stable detail pane keeps HSplitView divider steady and avoids NavigationStack hoisting toolbars into NSWindow across the split boundary
                ZStack {
                    ZStack {
                        switch selectedItem {
                        case .tasks:
                            AppTasksView()
                        case .myColleges:
                            MyCollegesView()
                                .id(myCollegesResetId)
                        case .sharedColleges:
                            ConnectionsView()
                                .id(sharedCollegesResetId)
                        case .profile:
                            ProfileView()
                        case .appSettings:
                            AppPreferencesView()
                        case nil:
                            HomeWelcomeView()
                        }
                    }
                    .id(selectedItem)
                    .transition(.opacity)
                }
                .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
                .background(Color(NSColor.windowBackgroundColor))
                .animation(AppMotion.micro, value: selectedItem)
            }
        }
    }
    
    private func selectTab(_ item: SidebarItem) {
        withAnimation(AppMotion.transition) {
            if selectedItem != item || item == .myColleges {
                myCollegesResetId = UUID()
            }
            if selectedItem != item || item == .sharedColleges {
                sharedCollegesResetId = UUID()
            }
            selectedItem = item
        }
    }
    
    @ViewBuilder
    private func sidebarRow(_ item: SidebarItem, showsSetupBadge: Bool = false) -> some View {
        let isSelected = (selectedItem == item)
        let isHovered = (hoveredItem == item)
        
        Button {
            selectTab(item)
        } label: {
            HStack(spacing: 8) {
                SwiftUI.Group {
                    if isSelected {
                        Capsule()
                            .fill(themeManager.selectedColor)
                            .matchedGeometryEffect(id: "sidebarActivePill", in: sidebarIndicatorNS)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 3, height: 16)
                
                HStack(spacing: 8) {
                    Image(systemName: item.systemImage)
                        .font(.body)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .foregroundStyle(themeManager.selectedColor)
                        .frame(width: 18, alignment: .center)
                    
                    Text(item.title)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .foregroundColor(isSelected ? themeManager.selectedColor : .primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                
                Spacer()
                
                if showsSetupBadge {
                    Text("Setup")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.2))
                        .foregroundColor(.orange)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(
                        isSelected
                            ? themeManager.selectedColor.opacity(0.14)
                            : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(AppMotion.micro) {
                hoveredItem = hovering ? item : (hoveredItem == item ? nil : hoveredItem)
            }
        }
    }
}

// MARK: - Welcome / Landing View

struct HomeWelcomeView: View {
    var authVM = AuthViewModel.shared
    
    var welcomeGreeting: String {
        if let username = authVM.currentProfile?.username, !username.isEmpty {
            return "Welcome back, @\(username)"
        } else if let name = authVM.currentProfile?.displayName, !name.isEmpty, !name.contains("@") {
            return "Welcome back, \(name)"
        }
        return "Welcome back"
    }
    
    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                // Header section
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(AppThemeManager.shared.selectedColor.opacity(0.12))
                            .frame(width: 68, height: 68)
                        
                        Image(systemName: "graduationcap.fill")
                            .font(.system(size: 32))
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                    }
                    .padding(.top, 24)
                    
                    VStack(spacing: 6) {
                        Text(welcomeGreeting)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(.primary)
                        
                        Text("Stay on top of school, college applications, and everything in between.")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 480)
                    }
                }
                
                // Informational Overview Cards
                VStack(spacing: 12) {
                    WelcomeInfoCard(
                        icon: "checklist",
                        iconColor: AppThemeManager.shared.selectedColor,
                        title: "Daily Tasks",
                        description: "Organize your schoolwork, daily deadlines, and personal to-dos in one focused planner."
                    )
                    
                    WelcomeInfoCard(
                        icon: "building.columns.fill",
                        iconColor: .indigo,
                        title: "My Colleges",
                        description: "Track target colleges, application deadlines, statuses, and personal notes as you apply."
                    )
                    
                    WelcomeInfoCard(
                        icon: "person.2.fill",
                        iconColor: .teal,
                        title: "Shared Colleges",
                        description: "Collaborate with friends and group members, compare college lists, and share application progress."
                    )
                }
                .frame(maxWidth: 540)
                
                // Subtle sidebar prompt
                HStack(spacing: 6) {
                    Image(systemName: "sidebar.left")
                        .font(.caption)
                    Text("Select a section from the sidebar to get started")
                        .font(.caption)
                }
                .foregroundColor(.secondary.opacity(0.7))
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(NSColor.windowBackgroundColor))
    }
}

struct WelcomeInfoCard: View {
    let icon: String
    let iconColor: Color
    let title: String
    let description: String
    
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(iconColor.opacity(0.12))
                    .frame(width: 36, height: 36)
                
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(iconColor)
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundColor(.primary)
                
                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }
}

// MARK: - Redesigned Profile View

struct ProfileView: View {
    var authVM = AuthViewModel.shared
    
    @State private var showingEditUsername = false
    @State private var showingSignOutConfirm = false
    @State private var isUpdatingShareToggle = false
    @State private var shareCollegesToggleValue = false
    @State private var shareToggleErrorMessage: String? = nil
    
    var profile: Profile? {
        authVM.currentProfile
    }
    
    var currentUsername: String? {
        profile?.username?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? profile?.username : nil
    }
    
    var body: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: "Profile")
            
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                // Header Banner
                HStack(spacing: 16) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 52))
                        .foregroundColor(AppThemeManager.shared.selectedColor)
                    
                    VStack(alignment: .leading, spacing: 4) {
                        if let uname = currentUsername {
                            Text("@\(uname)")
                                .font(.title)
                                .fontWeight(.bold)
                        } else {
                            Text("Account Profile")
                                .font(.title)
                                .fontWeight(.bold)
                        }
                        
                        Text(authVM.currentUserEmail ?? "Signed In")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    
                    Spacer()
                    
                    if authVM.needsUsernameSetup {
                        Text("Username Needed")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.18))
                            .foregroundColor(.orange)
                            .clipShape(Capsule())
                    } else {
                        Text("Active Account")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.green.opacity(0.15))
                            .foregroundColor(.green)
                            .clipShape(Capsule())
                    }
                }
                .padding(20)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                
                // Alert Banner: Incomplete profile (missing username)
                if authVM.needsUsernameSetup {
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundColor(.orange)
                        
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Choose Your Username")
                                .font(.headline)
                                .foregroundColor(.primary)
                            
                            Text("Your account does not have a username yet. Set a unique username to represent yourself to friends and collaborate on shared colleges.")
                                .font(.body)
                                .foregroundColor(.secondary)
                            
                            Button("Set Up Username") {
                                showingEditUsername = true
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .padding(.top, 4)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12))
                    .cornerRadius(10)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                    )
                }
                
                // Section 1: Account Identity (Username & Email)
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        Image(systemName: "person.text.rectangle")
                            .font(.title3)
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                        Text("Account Identity")
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                    
                    // Username row
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Username")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            if let uname = currentUsername {
                                Text("@\(uname)")
                                    .font(.title3)
                                    .fontWeight(.bold)
                                    .foregroundColor(.primary)
                            } else {
                                HStack(spacing: 6) {
                                    Text("Not set")
                                        .font(.body)
                                        .italic()
                                        .foregroundColor(.secondary)
                                    Text("Required")
                                        .font(.caption2)
                                        .fontWeight(.bold)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.2))
                                        .foregroundColor(.orange)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        
                        Spacer()
                        
                        HStack(spacing: 10) {
                            if let uname = currentUsername {
                                CopyCodeButton(textToCopy: uname, idleTitle: "Copy")
                            }
                            
                            Button(currentUsername == nil ? "Set Username" : "Edit Username") {
                                showingEditUsername = true
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    
                    // Email row (Read-only for safety)
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Email Address")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            Text(authVM.currentUserEmail ?? "Not available")
                                .font(.body)
                                .fontWeight(.medium)
                                .foregroundColor(.primary)
                            
                            Text("Managed securely via Supabase Auth.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                    }
                }
                .padding(20)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Section 2: Friend Code & Connections
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 8) {
                        Image(systemName: "person.2.circle")
                            .font(.title3)
                            .foregroundColor(AppThemeManager.shared.selectedColor)
                        Text("Friend Code")
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                    
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Your Unique Code")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            if let code = profile?.friendCode, !code.isEmpty {
                                Text(code)
                                    .font(.system(.title2, design: .monospaced))
                                    .fontWeight(.bold)
                                    .foregroundColor(.primary)
                                    .textSelection(.enabled)
                            } else if authVM.isFetchingProfile {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Loading...")
                                        .font(.body)
                                        .foregroundColor(.secondary)
                                }
                            } else if let profileError = authVM.profileErrorMessage {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(profileError)
                                        .font(.caption)
                                        .foregroundColor(.red)
                                    Button("Retry") {
                                        Task { await authVM.fetchProfile() }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            } else {
                                Text("Unavailable")
                                    .font(.body)
                                    .foregroundColor(.secondary)
                            }
                            
                            Text("Share this code with friends so they can connect with you and share colleges.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                        
                        if let code = profile?.friendCode, !code.isEmpty {
                            CopyCodeButton(
                                textToCopy: code,
                                idleTitle: "Copy Friend Code",
                                isProminent: true
                            )
                        }
                    }
                }
                .padding(20)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
                
                // Section 3: Privacy & Sharing Settings
                if let prof = profile {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "hand.raised")
                                .font(.title3)
                                .foregroundColor(AppThemeManager.shared.selectedColor)
                            Text("Sharing Preferences")
                                .font(.title3)
                                .fontWeight(.semibold)
                        }
                        
                        Toggle("Allow Connected Friends to View My Private Colleges", isOn: Binding(
                            get: { shareCollegesToggleValue },
                            set: { newValue in
                                Task { await updateShareColleges(newValue) }
                            }
                        ))
                        .font(.body)
                        .disabled(isUpdatingShareToggle)
                        
                        if let shareToggleErrorMessage {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                    .padding(.top, 1)
                                Text(shareToggleErrorMessage)
                                    .font(.caption)
                                    .foregroundColor(.red)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.1))
                            .cornerRadius(8)
                        }
                        
                        Text("When enabled, friends you have connected with can view your private college list (notes and requirements stay private).")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(20)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                    )
                    .onAppear {
                        shareCollegesToggleValue = prof.shareMyColleges
                    }
                    .onChange(of: prof.shareMyColleges) { _, newValue in
                        if !isUpdatingShareToggle {
                            shareCollegesToggleValue = newValue
                        }
                    }
                }
                
                // Section 4: Account Actions & Sign Out
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "gearshape")
                            .font(.title3)
                            .foregroundColor(.secondary)
                        Text("Account Actions")
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                    
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Sign Out")
                                .font(.body)
                                .fontWeight(.medium)
                            Text("You can sign back in anytime with your email and password.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                        
                        Button(role: .destructive) {
                            showingSignOutConfirm = true
                        } label: {
                            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                )
            }
            .padding(24)
            .frame(maxWidth: 820)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
        .sheet(isPresented: $showingEditUsername) {
            EditUsernameSheet(currentUsername: currentUsername ?? "")
        }
        .confirmationDialog(
            "Sign out of ourUnis?",
            isPresented: $showingSignOutConfirm,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive) {
                Task {
                    await authVM.signOut()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to sign out? You will need to enter your email and password to sign back in.")
        }
    }
    
    private func updateShareColleges(_ newValue: Bool) async {
        guard let p = profile else { return }
        let previousValue = p.shareMyColleges
        shareCollegesToggleValue = newValue
        shareToggleErrorMessage = nil
        isUpdatingShareToggle = true
        do {
            try await SupabaseManager.client
                .from("profiles")
                .update(ShareUpdatePayload(share_my_colleges: newValue))
                .eq("id", value: p.id)
                .execute()
            
            authVM.currentProfile?.shareMyColleges = newValue
            shareCollegesToggleValue = newValue
        } catch {
            print("Error updating share colleges toggle: \(error)")
            shareCollegesToggleValue = previousValue
            shareToggleErrorMessage = "Failed to update sharing preference: \(error.localizedDescription)"
        }
        isUpdatingShareToggle = false
    }
}

private nonisolated struct ShareUpdatePayload: Encodable, Sendable {
    let share_my_colleges: Bool
}

// MARK: - App Settings / Preferences View

struct AppPreferencesView: View {
    @Bindable var themeManager = AppThemeManager.shared
    
    var body: some View {
        VStack(spacing: 0) {
            DetailTabHeader(title: "App Settings")
            
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 8) {
                            Image(systemName: "paintpalette")
                                .font(.title3)
                                .foregroundColor(themeManager.selectedColor)
                            Text("Appearance")
                                .font(.title3)
                                .fontWeight(.semibold)
                        }
                        
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Accent Color")
                                    .font(.headline)
                                    .foregroundColor(.primary)
                                Text("Customize the highlight color used for active tabs, buttons, and icons across ourUnis.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            
                            Spacer()
                            
                            ColorPicker("Accent Color", selection: $themeManager.selectedColor, supportsOpacity: false)
                                .labelsHidden()
                        }
                        
                        Divider()
                        
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Presets")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            
                            HStack(spacing: 10) {
                                ForEach(AppThemeManager.presets) { preset in
                                    Button {
                                        withAnimation(AppMotion.quick) {
                                            themeManager.selectedColor = preset.color
                                        }
                                    } label: {
                                        Circle()
                                            .fill(preset.color)
                                            .frame(width: 22, height: 22)
                                            .overlay(
                                                Circle()
                                                    .stroke(Color.primary.opacity(0.18), lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help(preset.name)
                                }
                                
                                Spacer()
                                
                                Button("Reset to Default") {
                                    withAnimation(AppMotion.quick) {
                                        themeManager.resetToDefault()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!themeManager.hasCustomColor)
                            }
                        }
                        
                        Divider()
                        
                        HStack(spacing: 12) {
                            Text("Preview:")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            
                            Text("Active Badge")
                                .font(.caption2)
                                .fontWeight(.semibold)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(themeManager.selectedColor.opacity(0.14))
                                .foregroundColor(themeManager.selectedColor)
                                .clipShape(Capsule())
                            
                            Button("Sample Button") {}
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                    .padding(20)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.24), lineWidth: 1)
                    )
                }
                .padding(24)
                .frame(maxWidth: 820, alignment: .leading)
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
    }
}

// MARK: - Edit Username Sheet

struct EditUsernameSheet: View {
    let currentUsername: String
    
    @State private var usernameInput: String
    @State private var isSaving = false
    @State private var errorMessage: String? = nil
    @Environment(\.dismiss) private var dismiss
    
    init(currentUsername: String) {
        self.currentUsername = currentUsername
        _usernameInput = State(initialValue: currentUsername)
    }
    
    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(errorMessage)
                                .font(.callout)
                                .foregroundColor(.red)
                        }
                    }
                }
                
                Section {
                    TextField("Username", text: $usernameInput, prompt: Text("e.g. alex_smith"))
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                        .autocorrectionDisabled()
                } header: {
                    Text(currentUsername.isEmpty ? "Choose Username" : "Change Username")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("• 3 to 20 characters long")
                        Text("• Letters, numbers, and underscores only")
                        Text("• Cannot start or end with an underscore")
                        Text("• Must be unique across all ourUnis accounts")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(currentUsername.isEmpty ? "Set Username" : "Edit Username")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await handleSave() }
                    }
                    .disabled(isSaving || usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Checking and saving username...")
                        .padding(16)
                        .background(.ultraThinMaterial)
                        .cornerRadius(10)
                }
            }
        }
        .frame(minWidth: 440, minHeight: 320)
    }
    
    private func handleSave() async {
        let (isValid, validationError, trimmed) = UsernameValidator.validate(usernameInput)
        guard isValid else {
            errorMessage = validationError
            return
        }
        
        if trimmed == currentUsername {
            dismiss()
            return
        }
        
        isSaving = true
        errorMessage = nil
        
        do {
            try await AuthViewModel.shared.updateUsername(trimmed)
            dismiss()
        } catch {
            let msg = error.localizedDescription
            if msg.localizedCaseInsensitiveContains("unique") || msg.localizedCaseInsensitiveContains("23505") {
                errorMessage = "Username '\(trimmed)' is already taken. Please choose another."
            } else {
                errorMessage = msg
            }
            isSaving = false
        }
    }
}

#Preview {
    ContentView()
}
