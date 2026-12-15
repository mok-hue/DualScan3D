import SwiftUI

@main
struct DualScan3DApp: App {
    @StateObject private var scansManager = ScansManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(scansManager)
                .preferredColorScheme(.dark)
        }
    }
}
