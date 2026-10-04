import SwiftUI

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup("ourUnis") {
            ContentView()
                .frame(minWidth: 900, idealWidth: 1200, maxWidth: .infinity, minHeight: 600, idealHeight: 800, maxHeight: .infinity)
        }
        .defaultSize(width: 1200, height: 800)
    }
}
