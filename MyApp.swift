import SwiftUI

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup("ourUnis") {
            ContentView()
                .frame(minWidth: 900, idealWidth: 1200, maxWidth: .infinity, minHeight: 600, idealHeight: 800, maxHeight: .infinity)
                .handlesExternalEvents(preferring: Set(arrayLiteral: "*"), allowing: Set(arrayLiteral: "*"))
                .onOpenURL { url in
                    Task {
                        await AuthViewModel.shared.handleIncomingURL(url)
                    }
                }
        }
        .defaultSize(width: 1200, height: 800)
        .handlesExternalEvents(matching: Set(arrayLiteral: "*"))
    }
}
